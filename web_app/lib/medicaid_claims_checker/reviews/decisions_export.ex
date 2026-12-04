defmodule MedicaidClaimsChecker.Reviews.DecisionsExport do
  @moduledoc """
  The decisions report: every decision and sign-off recorded in a date
  range, as CSV (docs/CLAIM_REVIEW.md, "BA claim review").

  One row per `claim_reviews` row, oldest first. It names the claim, the
  BA and what they decided, with the findings they saw, but nothing that
  names a member: only the claim's ID is read from the stored claim. BAs'
  notes are included as written.

  Notes are free text, so any cell a spreadsheet would run as a formula
  (one starting with `=`, `+`, `-`, `@`, a tab or a carriage return) gets
  a leading `'`, which makes the spreadsheet show it as plain text.

  Dates are days in the app's time zone (America/New_York, as on every
  page); times in the file are UTC, in ISO 8601.
  """

  import Ecto.Query

  alias MedicaidClaimsChecker.{Repo, Reviews}
  alias MedicaidClaimsChecker.Reviews.Review

  @zone "America/New_York"

  # Most days one export can cover, so one request can't read the whole table.
  @max_days 366

  @headers [
    "review_id",
    "recorded_at_utc",
    "app_claim_number",
    "claim_id",
    "batch",
    "kind",
    "outcome",
    "why_reviewed",
    "ba_name",
    "ba_email",
    "rule_opinions",
    "note",
    "referral_review_id",
    "risk_when_decided",
    "rules_triggered_when_decided"
  ]

  def max_days, do: @max_days

  @doc """
  Checks a date range from a form: `{:ok, from, to}` with `Date`s, or
  `{:error, message}`.
  """
  def parse_range(from, to) do
    with {:ok, from} <- parse_date(from, "From"),
         {:ok, to} <- parse_date(to, "To") do
      cond do
        Date.compare(from, to) == :gt -> {:error, "The From date is after the To date."}
        Date.diff(to, from) >= @max_days -> {:error, "Choose at most #{@max_days} days."}
        true -> {:ok, from, to}
      end
    end
  end

  defp parse_date(value, label) do
    case Date.from_iso8601(to_string(value || "")) do
      {:ok, date} -> {:ok, date}
      _ -> {:error, "#{label} must be a date."}
    end
  end

  @doc """
  The CSV for reviews recorded from the start of `from` to the end of `to`
  (both days in America/New_York). Returns `{iodata, row_count}`.
  """
  def csv(%Date{} = from, %Date{} = to) do
    rows = from |> list(to) |> Enum.map(&row/1)
    {NimbleCSV.RFC4180.dump_to_iodata([@headers | rows]), length(rows)}
  end

  defp list(from, to) do
    starts = day_start(from)
    ends = to |> Date.add(1) |> day_start()

    from(r in Review,
      join: f in assoc(r, :edi_file),
      join: b in assoc(f, :batch),
      join: u in assoc(r, :user),
      where: r.inserted_at >= ^starts and r.inserted_at < ^ends,
      order_by: [asc: r.inserted_at, asc: r.id],
      select: %{
        review: r,
        user: u,
        edi_file_id: f.id,
        claim_id: fragment("?->>'claim_id'", f.json_output),
        batch: coalesce(b.batch_name, b.batch_id)
      }
    )
    |> Repo.all()
  end

  defp day_start(date), do: date |> DateTime.new!(~T[00:00:00], @zone) |> DateTime.shift_zone!("Etc/UTC")

  defp row(%{review: r, user: u} = entry) do
    findings = (r.snapshot || %{})["findings"] || %{}

    [
      r.id,
      r.inserted_at |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      entry.edi_file_id,
      entry.claim_id,
      entry.batch,
      if(r.kind == "sign_off", do: "Sign-off", else: "Decision"),
      Reviews.outcome_label(r.outcome),
      Reviews.reason_label(r.reason),
      name(u),
      u.email,
      r.rule_opinions |> Enum.sort() |> Enum.map_join("; ", fn {rule, opinion} -> "#{rule}: #{opinion}" end),
      r.note,
      r.confirms_review_id,
      findings["risk"],
      (findings["matched_results"] || []) |> Enum.map(& &1["rule"]) |> Enum.uniq() |> Enum.join("; ")
    ]
    |> Enum.map(&cell/1)
  end

  defp name(user) do
    [user.first_name, user.last_name] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" ")
  end

  @doc false
  # A spreadsheet runs a cell starting with these as a formula.
  def cell(nil), do: ""
  def cell(value) when is_integer(value), do: Integer.to_string(value)

  def cell(value) do
    text = to_string(value)
    if String.starts_with?(text, ["=", "+", "-", "@", "\t", "\r"]), do: "'" <> text, else: text
  end
end
