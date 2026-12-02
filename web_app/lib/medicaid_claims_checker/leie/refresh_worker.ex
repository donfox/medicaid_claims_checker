defmodule MedicaidClaimsChecker.Leie.RefreshWorker do
  @moduledoc """
  GenServer that downloads and imports the LEIE on the configured interval.

  Like `Nppes.RefreshWorker`, but simpler: the file is small and the import
  is one transaction taking seconds, so there is no cancel, no progress count
  and no download folder to clean up. The import runs in a supervised task so
  this process stays responsive to status queries.
  """

  use GenServer

  alias MedicaidClaimsChecker.Leie
  alias MedicaidClaimsChecker.Leie.{Importer, RefreshConfig}
  alias MedicaidClaimsChecker.Repo

  require Logger

  # Start after the NPPES worker's first check (10 s), not alongside it.
  @initial_delay_ms 20_000

  # After a failure, try again this soon (or at the next regular time).
  @retry_after_failure_seconds 6 * 3600

  @interrupted_message "The app stopped during this refresh. The exclusion list is unchanged."

  # --- Public API ---

  def start_link(_opts), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  def refresh_now, do: GenServer.cast(__MODULE__, :refresh_now)

  def update_config, do: GenServer.cast(__MODULE__, :update_config)

  def get_status, do: GenServer.call(__MODULE__, :get_status)

  # --- Callbacks ---

  @impl true
  def init(_) do
    # Off in tests: the timed check reads the database outside any test's
    # sandbox and would download the real list.
    scheduled? =
      Application.get_env(:medicaid_claims_checker, __MODULE__, [])
      |> Keyword.get(:scheduled, true)

    if scheduled?, do: recover_interrupted()
    timer_ref = if scheduled?, do: Process.send_after(self(), :tick, @initial_delay_ms)

    {:ok, %{timer_ref: timer_ref, refreshing: false, task_ref: nil, started_at: nil}}
  end

  @impl true
  def handle_call(:get_status, _from, state) do
    {:reply, %{refreshing: state.refreshing, started_at: state.started_at}, state}
  end

  @impl true
  def handle_cast(:refresh_now, %{refreshing: true} = state), do: {:noreply, state}

  def handle_cast(:refresh_now, state) do
    cancel_timer(state.timer_ref)
    {:noreply, start_import(state)}
  end

  def handle_cast(:update_config, %{refreshing: true} = state), do: {:noreply, state}

  def handle_cast(:update_config, state) do
    cancel_timer(state.timer_ref)
    {:noreply, %{state | timer_ref: schedule_next(RefreshConfig.get_or_create())}}
  end

  @impl true
  def handle_info(:tick, %{refreshing: true} = state), do: {:noreply, state}

  def handle_info(:tick, state) do
    config = RefreshConfig.get_or_create()

    if config.auto_refresh and due?(config) do
      {:noreply, start_import(state)}
    else
      {:noreply, %{state | timer_ref: schedule_next(config)}}
    end
  end

  def handle_info({ref, {:ok, count}}, %{task_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    config =
      RefreshConfig.get_or_create()
      |> RefreshConfig.changeset(%{
        last_status: "completed",
        last_refresh_at: now,
        last_row_count: count,
        last_error: nil
      })
      |> Repo.update!()

    Logger.info("LEIE refresh completed: #{count} exclusions")
    Leie.broadcast({:leie_status, %{status: :completed, row_count: count}})
    {:noreply, finished(state, schedule_next(config))}
  end

  def handle_info({ref, {:error, reason}}, %{task_ref: ref} = state) do
    Process.demonitor(ref, [:flush])
    handle_failure(state, reason)
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task_ref: ref} = state) do
    handle_failure(state, inspect(reason))
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @doc false
  # A refresh still marked "running" at start-up was cut off by the app
  # stopping. The transaction rolled back, so the list is unchanged.
  def recover_interrupted do
    case RefreshConfig.get_or_create() do
      %{last_status: "running"} = config ->
        Logger.warning("LEIE: the last refresh did not finish (the app stopped during it)")

        config
        |> RefreshConfig.changeset(%{last_status: "failed", last_error: @interrupted_message})
        |> Repo.update!()

      config ->
        config
    end
  end

  # --- Private helpers ---

  defp start_import(state) do
    config =
      RefreshConfig.get_or_create()
      |> RefreshConfig.changeset(%{last_status: "running", last_error: nil})
      |> Repo.update!()

    started_at = DateTime.utc_now() |> DateTime.truncate(:second)
    Logger.info("LEIE refresh starting (download from #{config.download_url})")
    Leie.broadcast({:leie_status, %{status: :running, started_at: started_at}})

    %Task{ref: ref} =
      Task.Supervisor.async_nolink(MedicaidClaimsChecker.TaskSupervisor, fn ->
        Importer.download_and_import(config.download_url)
      end)

    %{state | refreshing: true, task_ref: ref, timer_ref: nil, started_at: started_at}
  end

  defp handle_failure(state, reason) do
    error_msg = if is_binary(reason), do: reason, else: inspect(reason)

    config =
      RefreshConfig.get_or_create()
      |> RefreshConfig.changeset(%{last_status: "failed", last_error: error_msg})
      |> Repo.update!()

    Logger.error("LEIE refresh failed: #{error_msg}")
    Leie.broadcast({:leie_status, %{status: :failed, error: error_msg}})

    retry = min(@retry_after_failure_seconds, config.interval_seconds)
    timer_ref = if config.auto_refresh, do: schedule_tick(retry)
    {:noreply, finished(state, timer_ref)}
  end

  defp finished(state, timer_ref),
    do: %{state | refreshing: false, task_ref: nil, started_at: nil, timer_ref: timer_ref}

  defp due?(%{last_status: "failed"}), do: true
  defp due?(%{last_refresh_at: nil}), do: true

  defp due?(config),
    do:
      DateTime.diff(DateTime.utc_now(), config.last_refresh_at, :second) >=
        config.interval_seconds

  defp schedule_next(%{auto_refresh: false}), do: nil
  defp schedule_next(config), do: schedule_tick(config.interval_seconds)

  defp schedule_tick(seconds), do: Process.send_after(self(), :tick, seconds * 1_000)

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)
end
