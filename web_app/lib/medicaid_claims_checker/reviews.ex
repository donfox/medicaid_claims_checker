defmodule MedicaidClaimsChecker.Reviews do
  @moduledoc """
  BA claim review: the system recommends, a BA decides (docs/CLAIM_REVIEW.md,
  "BA claim review").

  A **decision** records an outcome, agree or disagree for each triggered
  rule, and a note:

  | Outcome                 | Final?                          |
  |-------------------------|---------------------------------|
  | problem_confirmed       | yes                             |
  | legitimate              | yes                             |
  | needs_more_info         | no, the claim stays open        |
  | refer_for_investigation | only once a second BA signs off |

  A final review cannot be changed: no new decision is accepted, so one BA
  cannot undo a referral a second BA signed off. To change it, a BA asks to
  **reopen** it, with a note (`request_reopen/3`), and a second BA approves
  or refuses (`record_reopen_sign_off/3`). Once approved, the claim is open
  again and takes a new decision; a refusal leaves the review final.

  A **sign-off** confirms or returns a referral. The BA who made the referral
  cannot sign it off, and each referral takes one sign-off. A returned
  referral leaves the claim open for a new decision. A referral is an
  outcome of review, never a finding of fraud.

  Changing a decision adds a row; nothing is overwritten. Each row keeps a
  snapshot of the findings the BA saw. Each decision and sign-off is
  written to the audit log (without its note, which may mention a member).

  Claims the rules engine flagged or could not assess can be reviewed, and
  so can clean claims picked for the **random audit sample**: when a batch
  is evaluated, each clean claim is picked with the chance set on the Admin
  page (`audit_sample_percent/0`, 1% by default), so BAs can see what the
  rules miss (docs/CLAIM_REVIEW.md, "Random audit sample").

  The **review queue** (`list_queue/2`) is every reviewable claim without a
  final decision, across all batches. A BA can take a claim from it
  (`assign/2`) and give it back (`release/2`); at most one BA has a claim.
  """

  import Ecto.Query

  alias MedicaidClaimsChecker.{Audit, Repo}
  alias MedicaidClaimsChecker.Accounts.AppSettings
  alias MedicaidClaimsChecker.Claims.{EdiFile, Findings}
  alias MedicaidClaimsChecker.Reviews.{Assignment, Review}

  @outcome_labels %{
    "problem_confirmed" => "Problem confirmed",
    "legitimate" => "Legitimate",
    "needs_more_info" => "Needs more information",
    "refer_for_investigation" => "Refer for investigation",
    "signed_off" => "Referral signed off",
    "returned" => "Referral returned",
    "reopen_requested" => "Reopening requested",
    "reopen_approved" => "Reopening approved",
    "reopen_refused" => "Reopening refused"
  }

  @reason_labels %{
    "flagged" => "Flagged by the rules",
    "not_assessed" => "Not assessed by the rules engine",
    "random_audit" => "Random audit"
  }

  @needs_note ~w(needs_more_info refer_for_investigation returned reopen_requested reopen_refused)

  def outcome_label(outcome), do: Map.get(@outcome_labels, outcome, outcome)
  def reason_label(reason), do: Map.get(@reason_labels, reason, reason)
  def decision_outcomes, do: Review.decision_outcomes()

  @doc "Whether this outcome needs a note."
  def needs_note?(outcome), do: outcome in @needs_note

  @doc "A claim's reviews, newest first, with their BAs loaded."
  def list_for_claim(edi_file_id) do
    Review
    |> where([r], r.edi_file_id == ^edi_file_id)
    |> order_by(desc: :inserted_at, desc: :id)
    |> preload(:user)
    |> Repo.all()
  end

  @doc """
  Why a claim would be reviewed: `{:ok, "flagged"}` when a rule was
  triggered, `{:ok, "not_assessed"}` when the engine could not check it,
  `{:ok, "random_audit"}` for a clean claim picked for the random audit
  sample, or `:not_reviewable` (clean and not picked, or not evaluated yet).
  """
  def review_reason(%EdiFile{status: "not_assessed"}), do: {:ok, "not_assessed"}

  def review_reason(%EdiFile{status: "evaluated"} = file) do
    cond do
      not clean_report?(file.evaluation_report) -> {:ok, "flagged"}
      file.audit_sampled_at != nil -> {:ok, "random_audit"}
      true -> :not_reviewable
    end
  end

  def review_reason(_), do: :not_reviewable

  @doc """
  Where a claim's review stands, from its reviews (newest first):

    * `%{state: :none}` - no decision yet
    * `%{state: :open, decision: d}` - needs more information
    * `%{state: :awaiting_sign_off, decision: d}` - a referral nobody has signed off
    * `%{state: :returned, decision: d, sign_off: s}` - a referral sent back
    * `%{state: :final, decision: d}` (and `sign_off: s` for a referral)
    * `%{state: :reopen_requested, decision: d, reopen: r, final: f}` - a BA
      asked to reopen the final review `f`; a second BA has not answered
    * `%{state: :reopened, decision: d, reopen: r, reopen_sign_off: a, final: f}` -
      reopening approved; a new decision is needed
  """
  def status(reviews) do
    case decision_status(reviews) do
      %{state: :final, decision: d} = final -> reopen_status(reviews, d, final)
      other -> other
    end
  end

  # A reopen request counts only if it is newer than the newest decision: a
  # decision recorded after an approved reopening closes it.
  defp reopen_status(reviews, decision, final) do
    case Enum.find(reviews, &(&1.kind == "reopen" and &1.id > decision.id)) do
      nil ->
        final

      reopen ->
        case Enum.find(reviews, &(&1.kind == "reopen_sign_off" and &1.confirms_review_id == reopen.id)) do
          nil ->
            %{state: :reopen_requested, decision: decision, reopen: reopen, final: final}

          %{outcome: "reopen_approved"} = a ->
            %{state: :reopened, decision: decision, reopen: reopen, reopen_sign_off: a, final: final}

          %{outcome: "reopen_refused"} ->
            final
        end
    end
  end

  defp decision_status(reviews) do
    case Enum.find(reviews, &(&1.kind == "decision")) do
      nil ->
        %{state: :none}

      %{outcome: "refer_for_investigation"} = d ->
        case Enum.find(reviews, &(&1.kind == "sign_off" and &1.confirms_review_id == d.id)) do
          nil -> %{state: :awaiting_sign_off, decision: d}
          %{outcome: "signed_off"} = s -> %{state: :final, decision: d, sign_off: s}
          %{outcome: "returned"} = s -> %{state: :returned, decision: d, sign_off: s}
        end

      %{outcome: "needs_more_info"} = d ->
        %{state: :open, decision: d}

      d ->
        %{state: :final, decision: d}
    end
  end

  @doc """
  Records `user`'s decision on `file`.

  `params`: "outcome", "rule_opinions" (%{rule => "agree" | "disagree"},
  one for every triggered rule), "note", and "based_on": the ID of the
  newest review the BA saw ("" for none). When another review was added
  since, nothing is saved, so a BA never decides over a decision they
  haven't seen.

  Returns `{:ok, review}` or `{:error, [message]}`.
  """
  def record_decision(user, %EdiFile{} = file, params) do
    file
    |> in_claim_lock(fn file, reviews ->
      findings = Findings.from_report(file.evaluation_report, file.status)
      outcome = params["outcome"]
      note = clean_note(params["note"])
      triggered = findings.matched_results |> Enum.map(& &1.rule) |> Enum.uniq()
      opinions = Map.take(params["rule_opinions"] || %{}, triggered)

      errors =
        []
        |> check(match?({:ok, _}, review_reason(file)), "This claim does not need a review.")
        # A final review stands: otherwise one BA could undo a referral a
        # second BA signed off.
        |> check(status(reviews).state != :final, "This claim's review is final. Ask to reopen it to change it.")
        |> check(
          status(reviews).state != :reopen_requested,
          "A request to reopen this review is waiting for a second BA."
        )
        |> check(outcome in Review.decision_outcomes(), "Choose an outcome.")
        |> check(
          Enum.all?(triggered, &(opinions[&1] in ["agree", "disagree"])),
          "Say whether you agree or disagree with each triggered rule."
        )
        |> check(note != nil or not needs_note?(outcome), "Add a note: #{outcome_label(outcome)} needs one.")
        |> check(based_on_newest?(params["based_on"], reviews), stale_message())

      with [] <- errors do
        {:ok, reason} = review_reason(file)

        insert("claim.decision_recorded", %{
          edi_file_id: file.id,
          user_id: user.id,
          kind: "decision",
          outcome: outcome,
          reason: reason,
          rule_opinions: opinions,
          note: note,
          snapshot: snapshot(findings)
        })
      end
    end)
    |> audit(user)
  end

  @doc """
  Records `user`'s sign-off of the referral `params["referral_id"]` on
  `file`: `params["result"]` is "signed_off" or "returned" (which needs a
  "note"). Only the claim's current decision can be signed off, once, and
  not by the BA who made it.

  Returns `{:ok, review}` or `{:error, [message]}`.
  """
  def record_sign_off(user, %EdiFile{} = file, params) do
    file
    |> in_claim_lock(fn file, reviews ->
      result = params["result"]
      note = clean_note(params["note"])
      status = status(reviews)

      referral =
        case status do
          %{state: :awaiting_sign_off, decision: d} -> if to_string(d.id) == to_string(params["referral_id"]), do: d
          _ -> nil
        end

      errors =
        []
        |> check(referral != nil, "There is no referral waiting for sign-off. #{stale_message()}")
        |> check(referral == nil or referral.user_id != user.id, "Another BA must sign off your referral.")
        |> check(result in Review.sign_off_outcomes(), "Choose sign off or return.")
        |> check(note != nil or not needs_note?(result), "Add a note saying why the referral is returned.")

      with [] <- errors do
        findings = Findings.from_report(file.evaluation_report, file.status)
        action = if result == "signed_off", do: "claim.referral_signed_off", else: "claim.referral_returned"

        insert(action, %{
          edi_file_id: file.id,
          user_id: user.id,
          kind: "sign_off",
          outcome: result,
          reason: referral.reason,
          confirms_review_id: referral.id,
          note: note,
          snapshot: snapshot(findings)
        })
      end
    end)
    |> audit(user)
  end

  @doc """
  `user` asks to reopen `file`'s final review. `params`: "note" (why;
  required) and "based_on" (the newest review the BA saw, as for a
  decision). The review stays final until a second BA approves.

  Returns `{:ok, review}` or `{:error, [message]}`.
  """
  def request_reopen(user, %EdiFile{} = file, params) do
    file
    |> in_claim_lock(fn file, reviews ->
      note = clean_note(params["note"])
      status = status(reviews)

      errors =
        []
        |> check(status.state == :final, "Only a final review can be reopened. #{stale_message()}")
        |> check(note != nil, "Add a note saying why the review should be reopened.")
        |> check(based_on_newest?(params["based_on"], reviews), stale_message())

      with [] <- errors do
        final_row = Map.get(status, :sign_off) || status.decision

        insert("claim.reopen_requested", %{
          edi_file_id: file.id,
          user_id: user.id,
          kind: "reopen",
          outcome: "reopen_requested",
          reason: status.decision.reason,
          confirms_review_id: final_row.id,
          note: note,
          snapshot: snapshot(Findings.from_report(file.evaluation_report, file.status))
        })
      end
    end)
    |> audit(user)
  end

  @doc """
  `user` answers the request to reopen `file`'s review: `params["reopen_id"]`
  names the request, `params["result"]` is "reopen_approved" or
  "reopen_refused" (which needs a "note"). The BA who asked cannot answer.

  Returns `{:ok, review}` or `{:error, [message]}`.
  """
  def record_reopen_sign_off(user, %EdiFile{} = file, params) do
    file
    |> in_claim_lock(fn file, reviews ->
      result = params["result"]
      note = clean_note(params["note"])
      status = status(reviews)

      request =
        case status do
          %{state: :reopen_requested, reopen: r} -> if to_string(r.id) == to_string(params["reopen_id"]), do: r
          _ -> nil
        end

      errors =
        []
        |> check(request != nil, "There is no request to reopen waiting for an answer. #{stale_message()}")
        |> check(request == nil or request.user_id != user.id, "Another BA must answer your request to reopen.")
        |> check(result in Review.reopen_sign_off_outcomes(), "Choose approve or refuse.")
        |> check(note != nil or not needs_note?(result), "Add a note saying why reopening is refused.")

      with [] <- errors do
        action = if result == "reopen_approved", do: "claim.reopen_approved", else: "claim.reopen_refused"

        insert(action, %{
          edi_file_id: file.id,
          user_id: user.id,
          kind: "reopen_sign_off",
          outcome: result,
          reason: request.reason,
          confirms_review_id: request.id,
          note: note,
          snapshot: snapshot(Findings.from_report(file.evaluation_report, file.status))
        })
      end
    end)
    |> audit(user)
  end

  ## Random audit sample

  @default_audit_sample_percent Decimal.new(1)

  @doc """
  Whether an evaluated claim's report is clean: no rule was triggered. Only
  clean claims can be picked for the random audit sample.
  """
  def clean_report?(report), do: Findings.from_report(report, "evaluated").matched_rules == 0

  @doc """
  The share of clean claims picked for the random audit sample, in percent
  (a Decimal, 0 to 100): the Admin page's setting, or the default when no
  admin has set one (1%; 0 in the test environment, config/test.exs).
  """
  def audit_sample_percent do
    case Repo.get(AppSettings, "singleton") do
      %AppSettings{audit_sample_percent: %Decimal{} = percent} -> percent
      _ -> default_audit_sample_percent()
    end
  end

  @doc "The percentage used until an admin sets one."
  def default_audit_sample_percent do
    case Application.get_env(:medicaid_claims_checker, :audit_sample_default_percent) do
      nil -> @default_audit_sample_percent
      percent -> Decimal.new(to_string(percent))
    end
  end

  @doc """
  Sets the random audit sample's percentage (0 to 100, at most two
  decimals; 0 stops the sample). Claims already picked stay picked.

  Returns `{:ok, percent}` or `{:error, message}`.
  """
  def set_audit_sample_percent(value) do
    settings = Repo.get(AppSettings, "singleton") || %AppSettings{key: "singleton"}

    settings
    |> AppSettings.audit_sample_changeset(%{audit_sample_percent: value})
    |> Repo.insert_or_update()
    |> case do
      {:ok, saved} ->
        {:ok, saved.audit_sample_percent}

      # Empty, not a number, or out of range: the one thing to fix is the same.
      {:error, %Ecto.Changeset{}} ->
        {:error, "Enter a percentage between 0 and 100."}
    end
  end

  @doc """
  Whether to pick one clean claim for the sample, at `percent` (from
  `audit_sample_percent/0`): a fresh random draw each call.
  """
  def pick_for_audit?(%Decimal{} = percent) do
    Decimal.compare(percent, 0) == :gt and :rand.uniform() * 100 < Decimal.to_float(percent)
  end

  ## Review queue

  @queue_states ~w(none open awaiting_sign_off returned reopen_requested reopened)
  @queue_reasons ~w(flagged not_assessed random_audit)
  @assignment_filters ~w(all mine unassigned)

  @doc "The review states the queue can be filtered by (see `status/1`)."
  def queue_states, do: @queue_states

  @doc "Why a claim is in the queue, as the queue can be filtered by (see `review_reason/1`)."
  def queue_reasons, do: @queue_reasons

  @doc "The assignment filters: all, mine or unassigned."
  def assignment_filters, do: @assignment_filters

  @doc """
  The review queue: claims the rules flagged or could not assess, and clean
  claims picked for the random audit sample, whose review is not final, across all batches, highest risk first and then
  oldest first. It reads nothing that names a member: only the claim's ID
  is taken from the stored claim.

  Options: `:assigned` ("all", "mine" or "unassigned"), `:state` (nil or
  one of `queue_states/0`), `:reason` (nil or one of `queue_reasons/0`) and
  `:limit` (default 200).

  Returns `%{entries: [...], total: n}`, where `total` counts every match.
  Each entry has `:id`, `:claim_id`, `:status`, `:received_at`, `:batch`,
  `:reason`, `:findings`, `:state`, `:decision_user_id` and `:assignee`
  (a `%User{}` or nil).
  """
  def list_queue(user, opts \\ []) do
    query = queue_query(user, opts[:assigned] || "all", opts[:state], opts[:reason])

    entries =
      query
      |> order_by([f, b],
        asc:
          fragment(
            "CASE ?->>'overallRisk' WHEN 'CriticalRisk' THEN 0 WHEN 'HighRisk' THEN 1 WHEN 'MediumRisk' THEN 2 ELSE 3 END",
            f.evaluation_report
          ),
        asc: b.inserted_at,
        asc: f.id
      )
      |> limit(^(opts[:limit] || 200))
      |> select([f, b, d, s, a, u, ro, ra], %{
        id: f.id,
        claim_id: fragment("?->>'claim_id'", f.json_output),
        status: f.status,
        evaluation_report: f.evaluation_report,
        received_at: b.inserted_at,
        batch: coalesce(b.batch_name, b.batch_id),
        decision_outcome: d.outcome,
        decision_user_id: d.user_id,
        sign_off_outcome: s.outcome,
        reopen_id: ro.id,
        reopen_user_id: ro.user_id,
        reopen_answer: ra.outcome,
        assignee: u
      })
      |> Repo.all()
      |> Enum.map(&queue_entry/1)

    %{entries: entries, total: count(query)}
  end

  @doc "How many claims are in the queue: `%{all: n, mine: n, unassigned: n}`."
  def queue_counts(user) do
    Map.new(@assignment_filters, &{String.to_atom(&1), count(queue_query(user, &1, nil, nil))})
  end

  defp count(query), do: query |> exclude(:order_by) |> select([f], count(f.id)) |> Repo.one()

  defp queue_query(user, assigned, state, reason) do
    newest_decisions =
      from(r in Review,
        where: r.kind == "decision",
        distinct: r.edi_file_id,
        order_by: [asc: r.edi_file_id, desc: r.inserted_at, desc: r.id],
        select: %{id: r.id, edi_file_id: r.edi_file_id, outcome: r.outcome, user_id: r.user_id}
      )

    newest_reopens =
      from(r in Review,
        where: r.kind == "reopen",
        distinct: r.edi_file_id,
        order_by: [asc: r.edi_file_id, desc: r.id],
        select: %{id: r.id, edi_file_id: r.edi_file_id, user_id: r.user_id}
      )

    from(f in EdiFile,
      join: b in assoc(f, :batch),
      left_join: d in subquery(newest_decisions),
      on: d.edi_file_id == f.id,
      left_join: s in Review,
      on: s.kind == "sign_off" and s.confirms_review_id == d.id,
      left_join: a in Assignment,
      on: a.edi_file_id == f.id,
      left_join: u in assoc(a, :user),
      # A reopen request newer than the newest decision, and its answer.
      left_join: ro in subquery(newest_reopens),
      on: ro.edi_file_id == f.id and ro.id > d.id,
      left_join: ra in Review,
      on: ra.kind == "reopen_sign_off" and ra.confirms_review_id == ro.id,
      # Reviewable: the same test as review_reason/1.
      where:
        f.status == "not_assessed" or
          (f.status == "evaluated" and
             (coalesce(fragment("(?->>'matchedRules')::int", f.evaluation_report), 0) > 0 or
                not is_nil(f.audit_sampled_at))),
      # Not final: the same test as status/1. A reopen request waiting for
      # an answer is listed, so a second BA sees it.
      where:
        is_nil(d.id) or d.outcome == "needs_more_info" or
          (d.outcome == "refer_for_investigation" and (is_nil(s.id) or s.outcome == "returned")) or
          (not is_nil(ro.id) and (is_nil(ra.id) or ra.outcome == "reopen_approved"))
    )
    |> filter_assigned(assigned, user)
    |> filter_state(state)
    |> filter_reason(reason)
  end

  defp filter_assigned(query, "mine", user), do: where(query, [f, b, d, s, a], a.user_id == ^user.id)
  defp filter_assigned(query, "unassigned", _user), do: where(query, [f, b, d, s, a], is_nil(a.id))
  defp filter_assigned(query, _all, _user), do: query

  defp filter_state(query, "reopen_requested"),
    do: where(query, [f, b, d, s, a, u, ro, ra], not is_nil(ro.id) and is_nil(ra.id))

  defp filter_state(query, "reopened"),
    do: where(query, [f, b, d, s, a, u, ro, ra], ra.outcome == "reopen_approved")

  defp filter_state(query, "none"), do: where(query, [f, b, d], is_nil(d.id))
  defp filter_state(query, "open"), do: where(query, [f, b, d], d.outcome == "needs_more_info")

  defp filter_state(query, "awaiting_sign_off"),
    do: where(query, [f, b, d, s], d.outcome == "refer_for_investigation" and is_nil(s.id))

  defp filter_state(query, "returned"),
    do: where(query, [f, b, d, s], d.outcome == "refer_for_investigation" and s.outcome == "returned")

  defp filter_state(query, _any), do: query

  # The same tests as review_reason/1.
  defp filter_reason(query, "not_assessed"), do: where(query, [f], f.status == "not_assessed")

  defp filter_reason(query, "flagged"),
    do: where(query, [f], f.status == "evaluated" and coalesce(fragment("(?->>'matchedRules')::int", f.evaluation_report), 0) > 0)

  defp filter_reason(query, "random_audit"),
    do:
      where(
        query,
        [f],
        f.status == "evaluated" and coalesce(fragment("(?->>'matchedRules')::int", f.evaluation_report), 0) == 0 and
          not is_nil(f.audit_sampled_at)
      )

  defp filter_reason(query, _any), do: query

  defp queue_entry(row) do
    state =
      case {row.reopen_id, row.reopen_answer, row.decision_outcome, row.sign_off_outcome} do
        {id, nil, _, _} when id != nil -> :reopen_requested
        {id, "reopen_approved", _, _} when id != nil -> :reopened
        {_, _, nil, _} -> :none
        {_, _, "needs_more_info", _} -> :open
        {_, _, "refer_for_investigation", "returned"} -> :returned
        {_, _, "refer_for_investigation", nil} -> :awaiting_sign_off
      end

    findings = Findings.from_report(row.evaluation_report, row.status)

    reason =
      cond do
        row.status == "not_assessed" -> "not_assessed"
        findings.matched_rules > 0 -> "flagged"
        true -> "random_audit"
      end

    row
    |> Map.take([:id, :claim_id, :status, :received_at, :batch, :decision_user_id, :reopen_user_id, :assignee])
    |> Map.merge(%{reason: reason, findings: findings, state: state})
  end

  @doc """
  `user` takes claim `edi_file_id` from the queue. Refused when the claim
  is not in the queue (not reviewable, or its review is final) or another
  BA already has it.

  Returns `{:ok, assignment}` or `{:error, message}`.
  """
  def assign(user, edi_file_id) do
    Repo.transaction(fn ->
      with %EdiFile{} = file <- Repo.one(from(e in EdiFile, where: e.id == ^edi_file_id, lock: "FOR UPDATE")),
           {:ok, _reason} <- review_reason(file),
           state when state != :final <- status(list_for_claim(file.id)).state,
           # The claim row is locked, so nobody can take it between this
           # check and the insert (the unique index is the backstop).
           nil <- Repo.get_by(Assignment, edi_file_id: file.id),
           {:ok, assignment} <-
             %Assignment{} |> Assignment.changeset(%{edi_file_id: file.id, user_id: user.id}) |> Repo.insert() do
        assignment
      else
        %Assignment{user_id: id} when id == user.id -> Repo.rollback("You already have this claim.")
        %Assignment{} -> Repo.rollback("Another BA has already taken this claim.")
        {:error, %Ecto.Changeset{}} -> Repo.rollback("Another BA has already taken this claim.")
        _ -> Repo.rollback("This claim no longer needs a review.")
      end
    end)
    |> case do
      {:ok, assignment} ->
        Audit.record(user, "claim.assigned", target: {"claim", assignment.edi_file_id})
        {:ok, assignment}

      error ->
        error
    end
  end

  @doc """
  `user` gives claim `edi_file_id` back to the queue. Only the BA who has
  it can release it.

  Returns `:ok` or `{:error, message}`.
  """
  def release(user, edi_file_id) do
    case Repo.delete_all(from(a in Assignment, where: a.edi_file_id == ^edi_file_id and a.user_id == ^user.id)) do
      {1, _} ->
        Audit.record(user, "claim.released", target: {"claim", edi_file_id})
        :ok

      {0, _} ->
        {:error, "You don't have this claim, so you can't release it."}
    end
  end

  # Runs `fun` with the claim locked, so two BAs saving at once are
  # handled one after the other and the second sees the first's review.
  defp in_claim_lock(%EdiFile{id: id}, fun) do
    Repo.transaction(fn ->
      file = Repo.one!(from(e in EdiFile, where: e.id == ^id, lock: "FOR UPDATE"))

      case fun.(file, list_for_claim(id)) do
        {:ok, result} -> result
        errors when is_list(errors) -> Repo.rollback(errors)
        {:error, errors} -> Repo.rollback(errors)
      end
    end)
  end

  defp insert(action, attrs) do
    case %Review{} |> Review.changeset(attrs) |> Repo.insert() do
      {:ok, review} -> {:ok, {review, action}}
      {:error, changeset} -> {:error, changeset_messages(changeset)}
    end
  end

  # Written after the review is committed: if the audit row fails, Audit
  # logs it and the BA's decision still stands (see Audit).
  defp audit({:ok, {review, action}}, user) do
    details = %{"review_id" => review.id, "outcome" => review.outcome, "reason" => review.reason}

    # What the row answers: a referral (sign-off), the final review a reopen
    # request is about, or the request (its approval or refusal).
    key =
      case review.kind do
        "sign_off" -> "referral_id"
        "reopen" -> "final_review_id"
        "reopen_sign_off" -> "reopen_id"
        _ -> nil
      end

    details = if key, do: Map.put(details, key, review.confirms_review_id), else: details

    Audit.record(user, action, target: {"claim", review.edi_file_id}, details: details)
    {:ok, review}
  end

  defp audit(error, _user), do: error

  defp changeset_messages(changeset) do
    Enum.map(changeset.errors, fn
      {:confirms_review_id, {msg, _}} -> "This #{msg}. #{stale_message()}"
      {field, {msg, _}} -> "#{field |> to_string() |> String.replace("_", " ") |> String.capitalize()} #{msg}."
    end)
  end

  defp based_on_newest?(based_on, reviews) do
    newest = reviews |> List.first() |> then(&(&1 && to_string(&1.id))) || ""
    to_string(based_on || "") == newest
  end

  defp stale_message, do: "Someone else has reviewed this claim since you opened it; reload to see their review."

  defp snapshot(findings), do: %{"findings" => findings}

  defp clean_note(note) when is_binary(note) do
    case String.trim(note) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp clean_note(_), do: nil

  defp check(errors, true, _message), do: errors
  defp check(errors, false, message), do: errors ++ [message]
end
