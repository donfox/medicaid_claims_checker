defmodule MedicaidClaimsChecker.Leie.Importer do
  @moduledoc """
  Imports the OIG List of Excluded Individuals/Entities (LEIE) into the
  `leie_exclusions` table.

  OIG publishes the whole current list as one CSV (`UPDATED.csv`, about
  85,000 rows and 11 MB), replaced monthly at the same URL. Each import:

  - upserts every row in the file, keyed by a hash of all its fields (the
    file has no ID, and one business may be listed once per address);
  - gives `removed_on` (today) to rows the file no longer lists. They are
    kept, never deleted: a provider OIG reinstated was still excluded on
    earlier service dates, and a late claim for one must still be caught.
    A row OIG corrected appears as the old row removed and a new one added.

  The whole import is one transaction, so the table never holds half a file.

  Entry points: `import_from_file/2` (a local CSV) and `download_and_import/2`.
  """

  import Ecto.Query

  alias MedicaidClaimsChecker.Leie.Exclusion
  alias MedicaidClaimsChecker.Repo

  require Logger

  # 21 fields a row; Postgres allows 65,535 parameters in one statement.
  @batch_size 2_000

  # A real file has about 85,000 rows. Far fewer means a truncated or wrong
  # download, which would otherwise mark nearly every exclusion removed.
  @min_rows 10_000

  # Header names in OIG's file; all are required.
  @columns [
    last_name: "LASTNAME",
    first_name: "FIRSTNAME",
    middle_name: "MIDNAME",
    business_name: "BUSNAME",
    general: "GENERAL",
    specialty: "SPECIALTY",
    upin: "UPIN",
    npi: "NPI",
    dob: "DOB",
    address: "ADDRESS",
    city: "CITY",
    state: "STATE",
    zip: "ZIP",
    exclusion_type: "EXCLTYPE",
    exclusion_date: "EXCLDATE",
    reinstatement_date: "REINDATE",
    waiver_date: "WAIVERDATE",
    waiver_state: "WVRSTATE"
  ]

  @date_fields [:dob, :exclusion_date, :reinstatement_date, :waiver_date]

  @doc """
  Downloads the LEIE CSV from `url` and imports it. Options as for
  `import_csv/2`. Returns `{:ok, row_count}` or `{:error, reason}`.
  """
  def download_and_import(url, opts \\ []) do
    Logger.info("LEIE: Downloading from #{url}")

    case Req.get(url, receive_timeout: 120_000, decode_body: false, retry: false) do
      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        Logger.info("LEIE: Download complete (#{byte_size(body)} bytes)")
        import_csv(body, opts)

      {:ok, %{status: status}} ->
        {:error, "Download failed with HTTP #{status}"}

      {:error, reason} ->
        {:error, "Download failed: #{inspect(reason)}"}
    end
  end

  @doc "Imports a local LEIE CSV file. Options as for `import_csv/2`."
  def import_from_file(path, opts \\ []) do
    case File.read(path) do
      {:ok, csv} -> import_csv(csv, opts)
      {:error, reason} -> {:error, "Could not read #{path}: #{:file.format_error(reason)}"}
    end
  end

  @doc """
  Imports LEIE CSV text.

  Options:
  - `:min_rows` — refuse a file with fewer usable rows (default #{@min_rows})
  - `:now` — the import time (tests set it so two imports differ)

  Returns `{:ok, row_count}` (distinct rows in the file) or `{:error, reason}`.
  """
  def import_csv(csv, opts \\ []) when is_binary(csv) do
    min_rows = Keyword.get(opts, :min_rows, @min_rows)
    now = Keyword.get_lazy(opts, :now, fn -> DateTime.utc_now() end) |> DateTime.truncate(:second)

    with {:ok, rows} <- parse(csv, now),
         :ok <- check_size(rows, min_rows) do
      save(rows, now)
    end
  rescue
    e in NimbleCSV.ParseError ->
      {:error, "LEIE file is not valid CSV: #{Exception.message(e)}"}
  end

  defp check_size(rows, min_rows) when length(rows) >= min_rows, do: :ok

  defp check_size(rows, min_rows) do
    {:error,
     "LEIE file has only #{length(rows)} usable rows (at least #{min_rows} expected); " <>
       "the existing list was kept"}
  end

  defp save(rows, now) do
    today = DateTime.to_date(now)

    {:ok, {removed, matched}} =
      Repo.transaction(
        fn ->
          rows
          |> Enum.chunk_every(@batch_size)
          |> Enum.each(fn batch ->
            Repo.insert_all(Exclusion, batch,
              on_conflict: {:replace, [:removed_on, :updated_at]},
              conflict_target: [:row_key]
            )
          end)

          # Every row in the file now has updated_at = now; older ones are
          # rows OIG no longer lists. Only the first missing import dates them.
          {removed, _} =
            from(e in Exclusion, where: e.updated_at < ^now and is_nil(e.removed_on))
            |> Repo.update_all(set: [removed_on: today])

          {removed, match_names()}
        end,
        timeout: :infinity
      )

    Logger.info(
      "LEIE: Import complete — #{length(rows)} exclusions, #{removed} newly removed, " <>
        "#{matched} without an NPI matched by name to an NPPES provider"
    )

    {:ok, length(rows)}
  end

  @doc """
  Sets `matched_npi` on each exclusion that has no NPI of its own: the NPI of
  the only NPPES individual with the same first and last name in the same
  state. Entries with no such individual, or with several, get none.

  A match is a guess, never confirmed: NPPES has no date of birth to tell
  namesakes apart, and most excluded people never had an NPI at all. (Tested
  on LEIE entries that do have an NPI, a unique match found the right one
  97% of the time; for entries without one it will be lower.) Matches are
  worked out afresh on every import, so they follow NPPES refreshes monthly.
  Returns the number of exclusions matched.
  """
  def match_names do
    Repo.update_all(from(e in Exclusion, where: not is_nil(e.matched_npi)),
      set: [matched_npi: nil]
    )

    %{num_rows: matched} =
      Repo.query!(
        """
        UPDATE leie_exclusions AS e SET matched_npi = m.npi
        FROM (
          SELECT x.id, min(p.npi) AS npi
          FROM leie_exclusions x
          JOIN nppes_providers p
            ON p.entity_type = 1
           AND p.state = x.state
           AND upper(p.provider_name) = upper(x.last_name) || ', ' || upper(x.first_name)
          WHERE x.npi IS NULL AND x.last_name IS NOT NULL AND x.first_name IS NOT NULL
            AND x.state IS NOT NULL
          GROUP BY x.id
          HAVING count(*) = 1
        ) AS m
        WHERE e.id = m.id
        """,
        [],
        timeout: :infinity
      )

    matched
  end

  ## Parsing

  @doc false
  def parse(csv, now) do
    case NimbleCSV.RFC4180.parse_string(csv, skip_headers: false) do
      [] ->
        {:error, "LEIE file is empty"}

      [header | data] ->
        with {:ok, cols} <- column_indices(header) do
          rows =
            data
            |> Enum.map(&parse_row(&1, cols, now))
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq_by(& &1.row_key)

          {:ok, rows}
        end
    end
  end

  @doc false
  def column_indices(header) do
    positions =
      header
      |> Enum.map(&(&1 |> String.replace_prefix("﻿", "") |> String.trim()))
      |> Enum.with_index()
      |> Map.new()

    missing = for {_field, name} <- @columns, not Map.has_key?(positions, name), do: name

    case missing do
      [] -> {:ok, Enum.map(@columns, fn {field, name} -> {field, positions[name]} end)}
      _ -> {:error, "LEIE file is missing columns: #{Enum.join(missing, ", ")}"}
    end
  end

  @doc false
  # Nil for a row without an exclusion type or a valid exclusion date: it
  # could never match a claim.
  def parse_row(row, cols, now) do
    raw =
      Enum.map(cols, fn {field, index} -> {field, row |> Enum.at(index, "") |> String.trim()} end)

    fields =
      Map.new(raw, fn
        {:npi, value} -> {:npi, parse_npi(value)}
        {field, value} when field in @date_fields -> {field, parse_date(value)}
        {field, ""} -> {field, nil}
        {field, value} -> {field, value}
      end)

    if fields.exclusion_type && fields.exclusion_date do
      Map.merge(fields, %{
        row_key: row_key(raw),
        removed_on: nil,
        inserted_at: now,
        updated_at: now
      })
    end
  end

  defp row_key(raw) do
    data = raw |> Enum.map(fn {_field, value} -> value end) |> Enum.join(<<31>>)
    :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
  end

  # OIG writes 0 when it has no NPI.
  defp parse_npi(value) do
    if Regex.match?(~r/\A\d{10}\z/, value), do: value
  end

  # OIG writes dates as YYYYMMDD, and 0 (or nothing) for none.
  @doc false
  def parse_date(<<y::binary-4, m::binary-2, d::binary-2>>) do
    case Date.from_iso8601("#{y}-#{m}-#{d}") do
      {:ok, date} -> date
      _ -> nil
    end
  end

  def parse_date(_), do: nil
end
