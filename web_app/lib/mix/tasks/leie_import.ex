defmodule Mix.Tasks.Leie.Import do
  @moduledoc """
  Imports the OIG List of Excluded Individuals/Entities (LEIE) into the
  `leie_exclusions` table.

  ## Usage

      mix leie.import                       # download OIG's current list
      mix leie.import /path/to/UPDATED.csv  # import a saved copy

  Rows OIG no longer lists are kept with `removed_on` set, never deleted.
  The Admin page's LEIE panel does the same download on a schedule; a
  successful run here updates that panel's status too.

  The file is at https://oig.hhs.gov/exclusions/exclusions_list.asp
  ("LEIE Downloadable Databases", the full UPDATED.csv).
  """

  use Mix.Task

  alias MedicaidClaimsChecker.Leie.{Importer, RefreshConfig}

  @shortdoc "Import the OIG LEIE exclusion list into leie_exclusions"

  @impl Mix.Task
  def run(args) when length(args) <= 1 do
    # No timed refreshes or scheduled fetches inside this task.
    for worker <- [
          MedicaidClaimsChecker.Nppes.RefreshWorker,
          MedicaidClaimsChecker.Leie.RefreshWorker
        ] do
      Application.put_env(:medicaid_claims_checker, worker, scheduled: false)
    end

    poller = Application.get_env(:medicaid_claims_checker, :config_poller, [])

    Application.put_env(
      :medicaid_claims_checker,
      :config_poller,
      Keyword.put(poller, :enabled, false)
    )

    Mix.Task.run("app.start")

    result =
      case args do
        [path] ->
          Mix.shell().info("Importing the LEIE from #{path} ...")
          Importer.import_from_file(path)

        [] ->
          url = RefreshConfig.get_or_create().download_url
          Mix.shell().info("Downloading the LEIE from #{url} ...")
          Importer.download_and_import(url)
      end

    case result do
      {:ok, count} ->
        RefreshConfig.get_or_create()
        |> RefreshConfig.changeset(%{
          last_status: "completed",
          last_refresh_at: DateTime.utc_now() |> DateTime.truncate(:second),
          last_row_count: count,
          last_error: nil
        })
        |> MedicaidClaimsChecker.Repo.update!()

        Mix.shell().info("Done. #{count} exclusions in leie_exclusions.")

      {:error, reason} ->
        Mix.raise("LEIE import failed: #{reason}")
    end
  end

  def run(_), do: Mix.raise("Usage: mix leie.import [/path/to/UPDATED.csv]")
end
