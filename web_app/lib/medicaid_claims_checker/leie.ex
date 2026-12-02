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

  def refresh_now, do: RefreshWorker.refresh_now()

  def get_status, do: RefreshWorker.get_status()

  def broadcast(message) do
    Phoenix.PubSub.broadcast(MedicaidClaimsChecker.PubSub, @topic, message)
  end
end
