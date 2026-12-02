defmodule MedicaidClaimsChecker.Leie.RefreshWorkerTest do
  @moduledoc """
  The worker's callbacks are called directly with a made-up state, so no
  real download runs.
  """
  use MedicaidClaimsChecker.DataCase, async: true

  import ExUnit.CaptureLog

  alias MedicaidClaimsChecker.Leie.{RefreshConfig, RefreshWorker}
  alias MedicaidClaimsChecker.Repo

  defp set_config(attrs),
    do: RefreshConfig.get_or_create() |> RefreshConfig.changeset(attrs) |> Repo.update!()

  defp running_state(ref),
    do: %{refreshing: true, task_ref: ref, timer_ref: nil, started_at: DateTime.utc_now()}

  test "the default is OIG's full list, refreshed monthly" do
    config = RefreshConfig.get_or_create()
    assert config.download_url == "https://oig.hhs.gov/exclusions/downloadables/UPDATED.csv"
    assert config.interval_seconds == 2_592_000
  end

  test "a refresh still marked running at start-up is recorded as failed, list unchanged" do
    set_config(%{last_status: "running"})

    log = capture_log(fn -> RefreshWorker.recover_interrupted() end)

    config = RefreshConfig.get_or_create()
    assert config.last_status == "failed"
    assert config.last_error =~ "The exclusion list is unchanged"
    assert log =~ "the last refresh did not finish"
  end

  test "a finished import records its time and row count" do
    set_config(%{last_status: "running"})
    ref = make_ref()

    capture_log(fn ->
      {:noreply, state} = RefreshWorker.handle_info({ref, {:ok, 84_198}}, running_state(ref))
      assert state.refreshing == false
      Process.cancel_timer(state.timer_ref)
    end)

    config = RefreshConfig.get_or_create()
    assert config.last_status == "completed"
    assert config.last_row_count == 84_198
    assert config.last_refresh_at
  end

  test "after a failure the next try is in 6 hours, not a whole interval" do
    set_config(%{last_status: "running", interval_seconds: 2_592_000})
    ref = make_ref()

    capture_log(fn ->
      {:noreply, state} =
        RefreshWorker.handle_info(
          {ref, {:error, "Download failed with HTTP 503"}},
          running_state(ref)
        )

      remaining = Process.read_timer(state.timer_ref)
      assert remaining > 0 and remaining <= 6 * 3600 * 1000
      Process.cancel_timer(state.timer_ref)
    end)

    config = RefreshConfig.get_or_create()
    assert config.last_status == "failed"
    assert config.last_error == "Download failed with HTTP 503"
  end

  test "with auto-refresh off, a failure schedules no retry" do
    set_config(%{last_status: "running", auto_refresh: false})
    ref = make_ref()

    capture_log(fn ->
      {:noreply, state} = RefreshWorker.handle_info({ref, {:error, "boom"}}, running_state(ref))
      assert state.timer_ref == nil
    end)
  end
end
