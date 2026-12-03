defmodule MedicaidClaimsChecker.Claims do
  @moduledoc """
  Context for claims processing: batches, EDI files, business rules, the rule
  catalogue, and NPPES provider validation.

  Batches group EDI files for a single ingestion run. Files progress through
  processing statuses: `translated → evaluated | not_assessed`.
  `not_assessed` means the engine returned an error for the claim (such as a
  timeout), so its rules were never checked; it is never counted as clean.
  Files in a batch whose evaluation failed stay `translated`. Evaluation
  stores the engine's report in `evaluation_report` alongside the claim in
  `json_output`; HighRisk/CriticalRisk reports are counted as flagged for
  review. The engine recommends; it never marks a claim fraudulent.

  Business rules (BA Rules) store DSL text sent to the rules engine.
  The rule catalogue is the registry of all rule names and types (Default,
  BA, ML). NPPES lookup validates provider NPIs against the local registry.
  """
  import Ecto.Query
  alias MedicaidClaimsChecker.{Leie, Repo}

  alias MedicaidClaimsChecker.Claims.{
    Batch,
    EdiFile,
    BusinessRule,
    RuleCatalogue,
    NppesProvider,
    SubmittedFile,
    Fingerprint
  }

  require Logger

  # --- Batch operations ---

  def get_batch(id), do: Repo.get(Batch, id)
  def get_batch!(id), do: Repo.get!(Batch, id)

  @doc "The batch with this batch_id, with its uploader loaded, or nil."
  def get_batch_by_batch_id(batch_id) do
    Batch |> Repo.get_by(batch_id: batch_id) |> Repo.preload(:uploaded_by)
  end

  def update_batch(%Batch{} = batch, attrs) do
    batch
    |> Batch.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Returns one page of batches, newest first, plus the total number of
  batches matching the filters (for paging).

  Options:
    * `:inserted_after` - only batches inserted after this `DateTime`
      (used to hide batches the user cleared from their display)
    * `:from` / `:to` - inclusive `DateTime` bounds on `inserted_at`
    * `:page` (default 1) and `:per_page` (default 20)

  Read-only; nothing is deleted or hidden at the database level.
  """
  def list_batches_page(opts \\ []) do
    page = max(Keyword.get(opts, :page, 1), 1)
    per_page = Keyword.get(opts, :per_page, 20)
    query = filter_batches(opts)

    batches =
      query
      |> order_by(desc: :inserted_at, desc: :id)
      |> limit(^per_page)
      |> offset(^((page - 1) * per_page))
      |> preload(:uploaded_by)
      |> Repo.all()

    {batches, Repo.aggregate(query, :count)}
  end

  @doc "Counts batches matching the same filters as `list_batches_page/1`."
  def count_batches(opts \\ []), do: opts |> filter_batches() |> Repo.aggregate(:count)

  defp filter_batches(opts) do
    Enum.reduce(opts, Batch, fn
      {:inserted_after, %DateTime{} = t}, q -> where(q, [b], b.inserted_at > ^t)
      {:from, %DateTime{} = t}, q -> where(q, [b], b.inserted_at >= ^t)
      {:to, %DateTime{} = t}, q -> where(q, [b], b.inserted_at <= ^t)
      _, q -> q
    end)
  end

  # --- Batch ingest ---

  # Ingests run one at a time under this Postgres advisory lock, so two
  # submissions of the same file or claim can't both pass the duplicate check.
  @ingest_lock_key 7_301_844_221

  @doc """
  Ingests a translated batch, refusing anything that was already submitted.

  Expects a map with:
    - "batch_id"  => unique string identifier
    - "source"    => origin description (e.g. "sftp://claims.example.com/daily")
    - "claims"    => list of %{"filename" => string, "claim" => map}, each
      optionally with "source_file" => %{"filename" => string, "sha256" => hex}
      naming the submitted file it came from (see `Claims.Fingerprint.file/1`)
    - optionally "rejected_files" => list of %{"filename" => string, "reason" => string}:
      files (or claims split from them) that could not be read, stored on the
      batch so Jobs History shows them
    - optionally "uploaded_by_id" => the id of the user who uploaded it
      (left out for a scheduled fetch)

  A claim is refused as a duplicate when its source file was submitted
  before, when the same claim (ignoring the X12 envelope) is in an earlier
  batch, or when it repeats an earlier claim in this submission. A batch
  that failed (the engine was unreachable, say, so its claims were never
  checked) doesn't count as an earlier submission: the file can simply be
  uploaded again. Each refusal
  is stored in `batch.duplicates` and names the earlier submission; the
  other claims are evaluated as usual. When no claim is left to evaluate
  (every claim a duplicate, or every file rejected) the batch is recorded as
  "failed" with no claims, so the refusals still show in history.

  With "allow_resubmission" => true, and only where the
  `:allow_test_resubmission` setting is on (development), nothing is
  refused: test files can be evaluated again. The batch name says so only
  when it holds something that would otherwise have been refused.

  Returns {:ok, %{batch: batch, edi_files: [...], duplicates: [...]}} or
  {:error, reason}.
  """
  def ingest_batch(%{"batch_id" => batch_id, "claims" => claims} = params)
      when is_list(claims) do
    source = Map.get(params, "source", "manual_upload")
    resubmit? = params["allow_resubmission"] == true and test_resubmission_allowed?()
    batch_name = Map.get(params, "batch_name") || default_batch_name(source)
    rejected = Map.get(params, "rejected_files") || []

    result =
      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock($1)", [@ingest_lock_key])

        {accepted, refusals, known_files} = split_duplicates(claims)

        {accepted, duplicates, batch_name} =
          cond do
            not resubmit? -> {accepted, refusals, batch_name}
            refusals == [] -> {accepted, [], batch_name}
            true -> {accept_all(claims), [], batch_name <> " (test re-submission)"}
          end

        batch_attrs = %{
          batch_id: batch_id,
          batch_name: batch_name,
          source: source,
          file_count: length(claims),
          status: "pending",
          started_at: DateTime.utc_now(),
          uploaded_by_id: params["uploaded_by_id"]
        }

        batch =
          case %Batch{} |> Batch.changeset(batch_attrs) |> Repo.insert() do
            {:ok, b} -> b
            {:error, changeset} -> Repo.rollback({:batch, changeset})
          end

        edi_files =
          Enum.map(accepted, fn {%{"filename" => filename, "claim" => claim_json}, fingerprint} ->
            file_attrs = %{
              filename: filename,
              file_path: "ingest://#{batch_id}/#{filename}",
              json_output: claim_json,
              claim_fingerprint: fingerprint,
              status: "translated",
              processed_at: DateTime.utc_now(),
              batch_id: batch.id
            }

            case %EdiFile{} |> EdiFile.changeset(file_attrs) |> Repo.insert() do
              {:ok, f} -> f
              {:error, changeset} -> Repo.rollback({:edi_file, filename, changeset})
            end
          end)

        record_submitted_files(claims, known_files, batch)

        batch =
          if duplicates == [] and rejected == [] do
            batch
          else
            refused_attrs =
              if edi_files == [],
                do: %{status: "failed", completed_at: DateTime.utc_now()},
                else: %{}

            batch
            |> Batch.changeset(
              Map.merge(refused_attrs, %{
                file_count: length(edi_files),
                duplicates: duplicates,
                rejected_files: rejected
              })
            )
            |> Repo.update!()
          end

        %{batch: batch, edi_files: edi_files, duplicates: duplicates}
      end)

    case result do
      {:ok, %{batch: batch, edi_files: [], duplicates: duplicates}} ->
        notice = refusals_notice(duplicates, rejected)
        Logger.warning("Batch #{batch.batch_id} not evaluated — #{notice}")

        Phoenix.PubSub.broadcast(
          MedicaidClaimsChecker.PubSub,
          MedicaidClaimsChecker.Claims.Evaluator.topic(),
          {:batch_failed, %{batch_id: batch.batch_id, reason: notice}}
        )

        result

      {:ok, %{batch: batch, duplicates: duplicates}} ->
        if duplicates != [] do
          Logger.warning("Batch #{batch.batch_id}: #{duplicates_notice(duplicates)}")
        end

        Logger.info("Batch #{batch.batch_id} ingested — launching auto-evaluation")

        unless Application.get_env(:medicaid_claims_checker, :skip_async_evaluation, false) do
          %{"batch_id" => batch.id}
          |> MedicaidClaimsChecker.Workers.BatchEvaluationWorker.new()
          |> Oban.insert!()
        end

        result

      _ ->
        result
    end
  end

  def ingest_batch(_), do: {:error, :invalid_payload}

  # --- Duplicate submissions ---

  @doc "Whether this deployment lets test uploads skip the duplicate check (development only)."
  def test_resubmission_allowed?,
    do: Application.get_env(:medicaid_claims_checker, :allow_test_resubmission, false) == true

  # A test re-submission: every claim is accepted.
  defp accept_all(claims), do: Enum.map(claims, &{&1, Fingerprint.claim(&1["claim"])})

  # Splits ingest entries into {accepted, duplicates, known_files}: accepted
  # is [{entry, claim_fingerprint}], duplicates are the refusal records stored
  # on the batch, and known_files maps already-submitted file hashes to their
  # earlier submission. A refused file is listed once, however many claims it
  # holds.
  defp split_duplicates(claims) do
    entries = Enum.map(claims, &{&1, Fingerprint.claim(&1["claim"])})
    known_files = previous_files(entries)
    known_claims = previous_claims(entries)

    {accepted, duplicates, _seen, _refused_files} =
      Enum.reduce(entries, {[], [], %{}, MapSet.new()}, fn {entry, fingerprint},
                                                           {acc, dups, seen, refused_files} ->
        file_sha = get_in(entry, ["source_file", "sha256"])

        cond do
          Map.has_key?(known_files, file_sha) ->
            if MapSet.member?(refused_files, file_sha) do
              {acc, dups, seen, refused_files}
            else
              dup = file_duplicate(entry["source_file"], known_files[file_sha])
              {acc, [dup | dups], seen, MapSet.put(refused_files, file_sha)}
            end

          Map.has_key?(known_claims, fingerprint) ->
            {acc, [claim_duplicate(entry, known_claims[fingerprint]) | dups], seen, refused_files}

          Map.has_key?(seen, fingerprint) ->
            {acc, [claim_duplicate(entry, %{filename: seen[fingerprint], batch: nil}) | dups],
             seen, refused_files}

          true ->
            {[{entry, fingerprint} | acc], dups, Map.put(seen, fingerprint, entry["filename"]),
             refused_files}
        end
      end)

    {Enum.reverse(accepted), Enum.reverse(duplicates), known_files}
  end

  defp previous_files(entries) do
    shas =
      entries
      |> Enum.map(fn {e, _} -> get_in(e, ["source_file", "sha256"]) end)
      |> Enum.reject(&is_nil/1)

    SubmittedFile
    |> join(:inner, [s], b in assoc(s, :batch))
    |> where([s, b], s.sha256 in ^shas and b.status != "failed")
    |> select([s, b], {s.sha256, %{filename: s.filename, batch: b}})
    |> Repo.all()
    |> Map.new()
  end

  # The earliest stored copy of each claim fingerprint outside failed batches.
  defp previous_claims(entries) do
    fingerprints = Enum.map(entries, fn {_, fp} -> fp end)

    EdiFile
    |> join(:inner, [f], b in assoc(f, :batch))
    |> where([f, b], f.claim_fingerprint in ^fingerprints and b.status != "failed")
    |> order_by([f], desc: f.inserted_at, desc: f.id)
    |> select([f, b], {f.claim_fingerprint, %{filename: f.filename, batch: b}})
    |> Repo.all()
    |> Map.new()
  end

  # A file last submitted in a failed batch already has a row (sha256 is
  # unique); it moves to this batch.
  defp record_submitted_files(claims, known_files, batch) do
    claims
    |> Enum.map(& &1["source_file"])
    |> Enum.reject(&(is_nil(&1) or Map.has_key?(known_files, &1["sha256"])))
    |> Enum.uniq_by(& &1["sha256"])
    |> Enum.each(fn %{"filename" => filename, "sha256" => sha} ->
      %SubmittedFile{}
      |> SubmittedFile.changeset(%{sha256: sha, filename: filename, batch_id: batch.id})
      |> Repo.insert!(
        on_conflict: {:replace, [:filename, :batch_id, :updated_at]},
        conflict_target: :sha256
      )
    end)
  end

  defp file_duplicate(source_file, previous) do
    Map.merge(
      %{"kind" => "file", "filename" => source_file["filename"]},
      previous_fields(previous)
    )
  end

  defp claim_duplicate(entry, previous) do
    Map.merge(
      %{
        "kind" => "claim",
        "filename" => entry["filename"],
        "claim_id" => entry["claim"]["claim_id"]
      },
      previous_fields(previous)
    )
  end

  # previous.batch is nil when the earlier copy is in the same submission.
  defp previous_fields(%{filename: filename, batch: nil}),
    do: %{"previous_filename" => filename, "previous_batch_id" => nil}

  defp previous_fields(%{filename: filename, batch: batch}) do
    %{
      "previous_filename" => filename,
      "previous_batch_id" => batch.batch_id,
      "previous_batch_name" => batch.batch_name,
      "previous_submitted_at" => DateTime.to_iso8601(batch.inserted_at)
    }
  end

  @doc "One-line description of a refused duplicate, naming the earlier submission."
  def describe_duplicate(%{"kind" => "file", "filename" => filename} = dup),
    do: "#{filename} was already submitted #{earlier_submission(dup)}"

  def describe_duplicate(%{"previous_batch_id" => nil} = dup),
    do:
      "#{claim_label(dup)} appears twice in this submission (first as #{dup["previous_filename"]})"

  def describe_duplicate(dup),
    do:
      "#{claim_label(dup)} was already submitted #{earlier_submission(dup)} as #{dup["previous_filename"]}"

  @doc "Summary of a batch's refused duplicates for upload messages and logs."
  def duplicates_notice([]), do: ""

  def duplicates_notice(duplicates) do
    shown = duplicates |> Enum.take(3) |> Enum.map_join(" | ", &describe_duplicate/1)
    more = length(duplicates) - 3
    more_text = if more > 0, do: " (and #{more} more)", else: ""
    "Refused as already submitted: #{shown}#{more_text}"
  end

  @doc "One-line description of a file that could not be read."
  def describe_rejected(%{"filename" => filename, "reason" => reason}),
    do: "#{filename}: #{reason}"

  @doc "Summary of rejected files for logs and messages."
  def rejected_notice([]), do: ""

  def rejected_notice(rejected) do
    shown = rejected |> Enum.take(3) |> Enum.map_join(" | ", &describe_rejected/1)
    more = length(rejected) - 3
    more_text = if more > 0, do: " (and #{more} more)", else: ""
    "Could not be read: #{shown}#{more_text}"
  end

  defp refusals_notice(duplicates, rejected) do
    [duplicates_notice(duplicates), rejected_notice(rejected)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(". ")
  end

  defp claim_label(%{"claim_id" => id, "filename" => filename}) when is_binary(id) and id != "",
    do: "claim #{id} (#{filename})"

  defp claim_label(%{"filename" => filename}), do: "claim in #{filename}"

  defp earlier_submission(dup) do
    when_text =
      case DateTime.from_iso8601(dup["previous_submitted_at"] || "") do
        {:ok, dt, _} ->
          " on " <>
            (dt
             |> DateTime.shift_zone!("America/New_York")
             |> Calendar.strftime("%b %d, %Y %I:%M %p %Z"))

        _ ->
          ""
      end

    "in \"#{dup["previous_batch_name"] || dup["previous_batch_id"]}\"#{when_text}"
  end

  # --- EDI File operations ---

  def update_edi_file_evaluation(%EdiFile{} = edi_file, attrs) do
    edi_file
    |> EdiFile.changeset(attrs)
    |> Repo.update()
  end

  def list_files_for_batch(batch_id) do
    EdiFile
    |> where([f], f.batch_id == ^batch_id)
    |> order_by(asc: :inserted_at, asc: :id)
    |> Repo.all()
  end

  @flag_for_review_risks ["HighRisk", "CriticalRisk"]

  @doc """
  One claim (an `edi_files` row) by its ID, with its batch and the batch's
  uploader loaded, for the claim page. nil when there is none or the ID is
  not a number.
  """
  def get_claim(id) when is_integer(id) do
    EdiFile |> Repo.get(id) |> Repo.preload(batch: :uploaded_by)
  end

  def get_claim(id) when is_binary(id) do
    case Integer.parse(id) do
      # Larger than a Postgres bigint would raise in the query.
      {n, ""} when n > 0 and n <= 9_223_372_036_854_775_807 -> get_claim(n)
      _ -> nil
    end
  end

  def get_claim(_), do: nil

  @doc """
  One batch's claims for the Jobs History display: `{files, total}`, where
  `files` holds at most `limit` claims (flagged ones first) and `total` is
  how many match. Only the columns the display shows are read; the stored
  claim (`json_output`) is not.

  `filter` is nil (all), "Clean" (evaluated, nothing matched, nothing left
  unchecked), "NotAssessed", or an `overallRisk` such as "HighRisk".
  """
  def list_batch_claims(batch_id, filter \\ nil, limit \\ 500) do
    query =
      EdiFile
      |> where([f], f.batch_id == ^batch_id)
      |> filter_batch_claims(filter)

    files =
      query
      |> order_by([f],
        asc:
          fragment(
            "CASE ?->>'overallRisk' WHEN 'CriticalRisk' THEN 0 WHEN 'HighRisk' THEN 1 WHEN 'MediumRisk' THEN 2 ELSE 3 END",
            f.evaluation_report
          ),
        asc: f.id
      )
      |> limit(^limit)
      |> select([f], %{
        id: f.id,
        filename: f.filename,
        status: f.status,
        error_message: f.error_message,
        evaluation_report: f.evaluation_report
      })
      |> Repo.all()

    {files, Repo.aggregate(query, :count)}
  end

  defp filter_batch_claims(query, nil), do: query

  defp filter_batch_claims(query, "Clean") do
    where(
      query,
      [f],
      f.status == "evaluated" and
        coalesce(fragment("(?->>'matchedRules')::int", f.evaluation_report), 0) == 0 and
        not coalesce(fragment("? -> 'results' @> '[{\"resultUndecided\": true}]'", f.evaluation_report), false)
    )
  end

  defp filter_batch_claims(query, "NotAssessed"), do: where(query, [f], f.status == "not_assessed")

  defp filter_batch_claims(query, risk) when is_binary(risk),
    do: where(query, [f], fragment("?->>'overallRisk'", f.evaluation_report) == ^risk)

  @doc "Returns true when an evaluation report warrants analyst review."
  def flagged_for_review?(%{"overallRisk" => risk}), do: risk in @flag_for_review_risks
  def flagged_for_review?(_report), do: false

  @doc """
  Returns a map of status counts for all edi_files in a batch, plus
  `flagged_for_review` (files whose report is HighRisk or CriticalRisk) and
  `clean` (evaluated files that are not flagged). `not_assessed` files were
  never checked, so they are counted on their own and never as clean.
  """
  def batch_summary(batch_id) do
    counts =
      EdiFile
      |> where([f], f.batch_id == ^batch_id)
      |> group_by([f], f.status)
      |> select([f], {f.status, count(f.id)})
      |> Repo.all()
      |> Map.new()

    %{
      total: Map.values(counts) |> Enum.sum(),
      evaluated: Map.get(counts, "evaluated", 0),
      not_assessed: Map.get(counts, "not_assessed", 0),
      flagged_for_review: count_flagged_for_review(batch_id),
      clean: count_clean(batch_id)
    }
  end

  defp count_clean(batch_id) do
    EdiFile
    |> where([f], f.batch_id == ^batch_id and f.status == "evaluated")
    |> where(
      [f],
      is_nil(fragment("?->>'overallRisk'", f.evaluation_report)) or
        fragment("?->>'overallRisk'", f.evaluation_report) not in @flag_for_review_risks
    )
    |> Repo.aggregate(:count)
  end

  defp count_flagged_for_review(batch_id) do
    EdiFile
    |> where([f], f.batch_id == ^batch_id)
    |> where(
      [f],
      fragment("?->>'overallRisk'", f.evaluation_report) in @flag_for_review_risks
    )
    |> Repo.aggregate(:count)
  end

  def list_active_business_rules do
    BusinessRule
    |> where([r], r.active == true)
    |> order_by(asc: :name)
    |> Repo.all()
  end

  def create_business_rule(attrs) do
    %BusinessRule{}
    |> BusinessRule.changeset(attrs)
    |> Repo.insert()
  end

  def update_business_rule(%BusinessRule{} = business_rule, attrs) do
    business_rule
    |> BusinessRule.changeset(attrs)
    |> Repo.update()
  end

  def delete_business_rule(%BusinessRule{} = business_rule) do
    Repo.delete(business_rule)
  end

  def get_business_rule_by_name(name), do: Repo.get_by(BusinessRule, name: name)

  @doc """
  The name written after `RULE` in a rule's text (`high_value_claim` in
  `RULE high_value_claim ...`), or nil. Results and Jobs History are labelled
  with this name, not the stored one. Blank lines and `--` comments before
  the rule are skipped, as the engine does.
  """
  def rule_name_in_text(text) when is_binary(text) do
    body =
      text
      |> String.split("\n")
      |> Enum.drop_while(fn line ->
        trimmed = String.trim(line)
        trimmed == "" or String.starts_with?(trimmed, "--")
      end)
      |> Enum.join("\n")

    case Regex.run(~r/\A\s*RULE\s+([[:alnum:]_]+)/u, body) do
      [_, name] -> name
      _ -> nil
    end
  end

  def rule_name_in_text(_), do: nil

  @doc """
  The stored name of another rule whose text uses `inner_name` after `RULE`
  (compared ignoring case), or nil. `except` is the stored name of the rule
  being edited, which is left out. Inactive and draft rules count too, since
  they can be switched on.
  """
  def rule_using_inner_name(inner_name, except \\ nil) when is_binary(inner_name) do
    wanted = String.downcase(inner_name)

    BusinessRule
    |> select([r], {r.name, r.rule_text})
    |> Repo.all()
    |> Enum.find_value(fn {stored, text} ->
      if stored != except and String.downcase(rule_name_in_text(text) || "") == wanted,
        do: stored
    end)
  end

  @doc """
  Creates a BA Rule: its `business_rules` row and its catalogue entry, in
  one transaction, so neither exists without the other. A name another
  catalogue entry already uses fails with that changeset's error.
  """
  def create_rule_with_entry(rule_attrs, entry_attrs) do
    Repo.transaction(fn ->
      with {:ok, rule} <- create_business_rule(rule_attrs),
           {:ok, entry} <- create_catalogue_entry(entry_attrs) do
        {rule, entry}
      else
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  @doc "Updates a BA Rule and its catalogue entry together (see `create_rule_with_entry/2`)."
  def update_rule_with_entry(%BusinessRule{} = rule, rule_attrs, %RuleCatalogue{} = entry, entry_attrs) do
    Repo.transaction(fn ->
      with {:ok, rule} <- update_business_rule(rule, rule_attrs),
           {:ok, entry} <- update_catalogue_entry(entry, entry_attrs) do
        {rule, entry}
      else
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  # --- Rule Catalogue operations ---

  def list_catalogue_entries do
    RuleCatalogue
    |> order_by([c], asc: c.entry_type, asc: c.name)
    |> Repo.all()
  end

  def get_catalogue_entry(id), do: Repo.get(RuleCatalogue, id)

  def create_catalogue_entry(attrs) do
    %RuleCatalogue{}
    |> RuleCatalogue.changeset(attrs)
    |> Repo.insert()
  end

  def update_catalogue_entry(%RuleCatalogue{} = entry, attrs) do
    entry
    |> RuleCatalogue.changeset(attrs)
    |> Repo.update()
  end

  def delete_catalogue_entry(%RuleCatalogue{} = entry) do
    Repo.delete(entry)
  end

  def toggle_catalogue_status(%RuleCatalogue{status: "Retired"}), do: {:error, :retired}

  def toggle_catalogue_status(%RuleCatalogue{status: "Not connected"}),
    do: {:error, :not_connected}

  @doc """
  Switches a catalogue entry between Active and Inactive, and sets its
  `business_rules` row's `active` flag to match the new status, in one
  transaction. Setting `active` from the status (rather than flipping it)
  means the two can't drift apart. Entries with no `business_rules` row
  (ML Models, NPPESProviderLookup) change status only; Not connected
  entries can't be toggled at all.
  """
  def toggle_catalogue_status(%RuleCatalogue{} = entry) do
    new_status = if entry.status == "Active", do: "Inactive", else: "Active"

    Repo.transaction(fn ->
      with {:ok, updated} <- update_catalogue_entry(entry, %{status: new_status}),
           :ok <- sync_business_rule_active(updated) do
        updated
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp sync_business_rule_active(%RuleCatalogue{name: name, status: status}) do
    case get_business_rule_by_name(name) do
      nil ->
        :ok

      rule ->
        case update_business_rule(rule, %{active: status == "Active"}) do
          {:ok, _rule} -> :ok
          {:error, changeset} -> {:error, changeset}
        end
    end
  end

  # --- NPPES Provider Lookup ---

  def lookup_npi(npi_string) do
    case Repo.get(NppesProvider, npi_string) do
      nil -> {:error, :not_found}
      provider -> {:ok, provider}
    end
  end

  @doc """
  Checks one NPI against the NPPES registry on each service date (a `Date`
  or a list of them). On every date the NPI must already have been issued,
  be active (not deactivated, or reactivated), and still be listed by CMS.
  Returns `:ok` or `{:reject, reason}` for the earliest failing date.
  """
  def validate_provider_npi(npi_string, service_dates) do
    case lookup_npi(npi_string) do
      {:error, :not_found} ->
        {:reject, "NPI #{npi_string} not found in NPPES registry"}

      {:ok, provider} ->
        service_dates
        |> List.wrap()
        |> Enum.sort(Date)
        |> Enum.find_value(:ok, &provider_problem(provider, npi_string, &1))
    end
  end

  defp provider_problem(provider, npi, date) do
    cond do
      not NppesProvider.issued_by?(provider, date) ->
        {:reject,
         "Provider NPI #{npi} was not issued until #{provider.enumeration_date}, service rendered on #{date}"}

      not NppesProvider.active_on_date?(provider, date) ->
        {:reject,
         "Provider NPI #{npi} was deactivated on #{provider.deactivation_date}, service rendered on #{date}"}

      not NppesProvider.listed_on?(provider, date) ->
        {:reject,
         "Provider NPI #{npi} has not been in the NPPES file since #{provider.dropped_on}, service rendered on #{date}"}

      true ->
        nil
    end
  end

  @doc """
  Validates all NPIs on a claim against the NPPES registry.

  Checks the provider (`provider.npi`), the rendering provider
  (`rendering_provider.npi`, or `claim.rendering_provider.npi` in the X12
  schema) and the billing provider (`billing_provider.npi`) on every service
  date on the claim, so a line rendered after a deactivation is caught even
  when earlier lines are fine. Dates are judged as of the service, not today:
  claims often arrive months later. Returns `:ok` if every NPI passes on
  every date, `{:reject, reason}` on the first failure.

  Returns `:ok` when no NPIs are present (NPI presence is enforced elsewhere).
  """
  def validate_claim_providers(claim_json) do
    npis = claim_npis(claim_json)

    case extract_service_dates(claim_json) do
      [] ->
        {:reject, "No service date found on claim — cannot validate provider NPI"}

      dates ->
        Enum.reduce_while(npis, :ok, fn npi, :ok ->
          case validate_provider_npi(npi, dates) do
            :ok -> {:cont, :ok}
            {:reject, reason} -> {:halt, {:reject, reason}}
          end
        end)
    end
  end

  @doc """
  Checks the claim's provider NPIs (the same ones `validate_claim_providers/1`
  checks) against the OIG exclusion list on every service date. Returns
  `:ok`, or `{:reject, reason}` for the first NPI excluded on a service date.

  Only NPIs are matched: most LEIE entries carry no NPI, so an excluded
  provider listed without one is not caught. A claim with no service date
  is `:ok` here; the NPPES check already rejects it.
  """
  def check_excluded_providers(claim_json) do
    dates = extract_service_dates(claim_json)

    claim_json
    |> claim_npis()
    |> Enum.find_value(:ok, fn npi ->
      case Leie.check_npi(npi, dates) do
        :ok -> nil
        {:excluded, exclusion, date} -> {:reject, exclusion_reason(npi, exclusion, date)}
      end
    end)
  end

  defp exclusion_reason(npi, exclusion, date) do
    base =
      "Provider NPI #{npi} is on the OIG exclusion list (LEIE) from #{exclusion.exclusion_date} " <>
        "(exclusion type #{exclusion.exclusion_type}), service rendered on #{date}"

    case exclusion.removed_on do
      nil -> base
      removed -> base <> "; OIG stopped listing it on #{removed}, so it may have been reinstated by then"
    end
  end

  @doc """
  Checks the claim's provider NPIs against the exclusion-list entries matched
  to them by name and state only (`Leie.check_name_match/2`). Returns `:ok`,
  or `{:review, reason}` for the first possible match in force on a service
  date. An NPI with a confirmed exclusion is left to
  `check_excluded_providers/1`, so a claim never gets both for one NPI.

  A possible match asks a BA to check; it never rejects the claim.
  """
  def check_possible_excluded_providers(claim_json) do
    dates = extract_service_dates(claim_json)

    claim_json
    |> claim_npis()
    |> Enum.find_value(:ok, fn npi ->
      with :ok <- Leie.check_npi(npi, dates),
           {:excluded, exclusion, date} <- Leie.check_name_match(npi, dates) do
        {:review, possible_match_reason(npi, exclusion, date)}
      else
        _ -> nil
      end
    end)
  end

  defp possible_match_reason(npi, e, date) do
    details =
      [
        e.dob && "born #{e.dob}",
        [e.address, e.city, e.state] |> Enum.reject(&is_nil/1) |> Enum.join(", "),
        e.specialty
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join("; ")

    "Possible match, not confirmed: provider NPI #{npi} is the only NPPES individual named " <>
      "#{e.last_name}, #{e.first_name} in #{e.state}, and the OIG exclusion list (LEIE) has an entry " <>
      "with that name and state but no NPI, excluded from #{e.exclusion_date} " <>
      "(exclusion type #{e.exclusion_type}), service rendered on #{date}. " <>
      "Check the LEIE entry (#{details}) before acting: it may be someone else with the same name."
  end

  @doc """
  Whether a check done in Elixir (`NPPESProviderLookup`, `ExcludedProvider`)
  should run: true unless its catalogue entry exists and is not Active, so
  switching it off on the Business Rules page stops it. A database without
  the entry (seeds not run) still runs the check.
  """
  def provider_check_on?(name) do
    not Repo.exists?(from(r in RuleCatalogue, where: r.name == ^name and r.status != "Active"))
  end

  defp claim_npis(claim_json) do
    [
      ["provider", "npi"],
      ["rendering_provider", "npi"],
      ["claim", "rendering_provider", "npi"],
      ["billing_provider", "npi"]
    ]
    |> Enum.map(&get_in(claim_json, &1))
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.uniq()
  end

  defp extract_service_dates(claim_json) do
    # service_lines may be at top level or nested under "claim"
    service_lines =
      claim_json["service_lines"] ||
        get_in(claim_json, ["claim", "service_lines"]) ||
        []

    dates =
      service_lines
      |> Enum.flat_map(fn line ->
        [line["date_of_service"], line["service_date"]]
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.flat_map(fn str ->
        case parse_date(str) do
          {:ok, d} -> [d]
          _ -> []
        end
      end)

    Enum.uniq(dates)
  end

  # Parses ISO 8601 (2026-03-10) or compact (20260310) date strings
  defp parse_date(<<y::binary-size(4), "-", m::binary-size(2), "-", d::binary-size(2)>>) do
    Date.from_iso8601("#{y}-#{m}-#{d}")
  end

  defp parse_date(<<y::binary-size(4), m::binary-size(2), d::binary-size(2)>>) do
    Date.from_iso8601("#{y}-#{m}-#{d}")
  end

  defp parse_date(_), do: :error

  defp default_batch_name(source) do
    timestamp = format_eastern_timestamp()

    case source do
      "ui_upload" -> "UI Upload - #{timestamp}"
      "manual_upload" -> "Manual Upload - #{timestamp}"
      other -> "#{other} - #{timestamp}"
    end
  end

  defp format_eastern_timestamp do
    DateTime.utc_now()
    |> DateTime.shift_zone!("America/New_York")
    |> Calendar.strftime("%b %d, %Y %I:%M %p %Z")
  end
end
