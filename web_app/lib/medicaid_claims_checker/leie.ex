defmodule MedicaidClaimsChecker.Leie do
  @moduledoc """
  Context for the OIG List of Excluded Individuals/Entities (LEIE): its
  refresh settings and status. The `ExcludedProvider` rule and the ML
  service read the `leie_exclusions` table it keeps current.
  """

  import Ecto.Query

  alias MedicaidClaimsChecker.Leie.{Exclusion, RefreshConfig, RefreshWorker}
  alias MedicaidClaimsChecker.Repo

  @topic "leie_refresh"

  def topic, do: @topic

  def get_refresh_config, do: RefreshConfig.get_or_create()

  def update_refresh_config(attrs) do
    case RefreshConfig.get_or_create() |> RefreshConfig.changeset(attrs) |> Repo.update() do
      {:ok, updated} = result ->
        RefreshWorker.update_config()
        broadcast({:leie_config_updated, updated})
        result

      error ->
        error
    end
  end

  @doc "Exclusions OIG currently lists (not removed)."
  def listed_count do
    Repo.aggregate(from(e in Exclusion, where: is_nil(e.removed_on)), :count)
  end

  @doc "Currently listed exclusions that carry an NPI."
  def listed_with_npi_count do
    Repo.aggregate(
      from(e in Exclusion, where: is_nil(e.removed_on) and not is_nil(e.npi)),
      :count
    )
  end

  @doc """
  Checks one NPI against the exclusion list on each service date (a `Date`
  or a list of them). Returns `:ok`, or `{:excluded, exclusion, date}` for
  the earliest date on which an exclusion for that NPI was in force.

  An exclusion is in force from its `exclusion_date` until its
  `reinstatement_date`, or until OIG stopped listing it (`removed_on`).
  `removed_on` is the date of the first refresh that missed the row, up to a
  month after the reinstatement itself, so a claim in that gap is flagged
  and the finding says the provider may since have been reinstated.
  """
  def check_npi(npi, service_dates), do: check(:npi, npi, service_dates)

  @doc """
  Like `check_npi/2`, for the exclusions matched to `npi` by name only
  (`matched_npi`, see `Leie.Importer.match_names/0`): possible matches, never
  confirmed.
  """
  def check_name_match(npi, service_dates), do: check(:matched_npi, npi, service_dates)

  defp check(column, npi, service_dates) do
    dates = service_dates |> List.wrap() |> Enum.sort(Date)

    exclusions =
      Repo.all(from(e in Exclusion, where: field(e, ^column) == ^npi, order_by: e.exclusion_date))

    Enum.find_value(dates, :ok, fn date ->
      case Enum.find(exclusions, &in_force?(&1, date)) do
        nil -> nil
        exclusion -> {:excluded, exclusion, date}
      end
    end)
  end

  @doc false
  def in_force?(%Exclusion{} = e, date) do
    Date.compare(e.exclusion_date, date) != :gt and
      before?(date, e.reinstatement_date) and before?(date, e.removed_on)
  end

  defp before?(_date, nil), do: true
  defp before?(date, limit), do: Date.compare(date, limit) == :lt

  def refresh_now, do: RefreshWorker.refresh_now()

  def get_status, do: RefreshWorker.get_status()

  def broadcast(message) do
    Phoenix.PubSub.broadcast(MedicaidClaimsChecker.PubSub, @topic, message)
  end
end
