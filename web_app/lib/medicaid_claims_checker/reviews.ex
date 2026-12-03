defmodule MedicaidClaimsChecker.Reviews do
  @moduledoc """
  BA claim review: the system recommends, a BA decides (docs/ML_PLAN.md,
  "BA claim review").

  A **decision** records an outcome, agree or disagree for each triggered
  rule, and a note:

  | Outcome                 | Final?                          |
  |-------------------------|---------------------------------|
  | problem_confirmed       | yes                             |
  | legitimate              | yes                             |
  | needs_more_info         | no, the claim stays open        |
  | refer_for_investigation | only once a second BA signs off |

  A **sign-off** confirms or returns a referral. The BA who made the referral
  cannot sign it off, and each referral takes one sign-off. A returned
  referral leaves the claim open for a new decision. A referral is an
  outcome of review, never a finding of fraud.

  Changing a decision adds a row; nothing is overwritten. Each row keeps a
  snapshot of the findings the BA saw. Each decision and sign-off is
  written to the audit log (without its note, which may mention a member).

  For now only claims the rules engine flagged or could not assess can be
  reviewed. Clean claims will be reviewable through the random audit
  sample once it is built (docs/ML_PLAN.md, "Limits of the whole system").
  """

  import Ecto.Query

  alias MedicaidClaimsChecker.{Audit, Repo}
  alias MedicaidClaimsChecker.Claims.{EdiFile, Findings}
  alias MedicaidClaimsChecker.Reviews.Review

  @outcome_labels %{
    "problem_confirmed" => "Problem confirmed",
    "legitimate" => "Legitimate",
    "needs_more_info" => "Needs more information",
    "refer_for_investigation" => "Refer for investigation",
    "signed_off" => "Referral signed off",
    "returned" => "Referral returned"
  }

  @reason_labels %{
    "flagged" => "Flagged by the rules",
    "not_assessed" => "Not assessed by the rules engine",
    "random_audit" => "Random audit"
  }

  @needs_note ~w(needs_more_info refer_for_investigation returned)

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
  triggered, `{:ok, "not_assessed"}` when the engine could not check it, or
  `:not_reviewable` (clean, or not evaluated yet).
  """
  def review_reason(%EdiFile{status: "not_assessed"}), do: {:ok, "not_assessed"}

  def review_reason(%EdiFile{status: "evaluated"} = file) do
    if Findings.from_report(file.evaluation_report, file.status).matched_rules > 0,
      do: {:ok, "flagged"},
      else: :not_reviewable
  end

  def review_reason(_), do: :not_reviewable

  @doc """
  Where a claim's review stands, from its reviews (newest first):

    * `%{state: :none}` - no decision yet
    * `%{state: :open, decision: d}` - needs more information
    * `%{state: :awaiting_sign_off, decision: d}` - a referral nobody has signed off
    * `%{state: :returned, decision: d, sign_off: s}` - a referral sent back
    * `%{state: :final, decision: d}` (and `sign_off: s` for a referral)
  """
  def status(reviews) do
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

    details =
      if review.confirms_review_id,
        do: Map.put(details, "referral_id", review.confirms_review_id),
        else: details

    Audit.record(user, action, target: {"claim", review.edi_file_id}, details: details)
    {:ok, review}
  end

  defp audit(error, _user), do: error

  defp changeset_messages(changeset) do
    Enum.map(changeset.errors, fn
      {:confirms_review_id, {msg, _}} -> "This referral #{msg}. #{stale_message()}"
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
