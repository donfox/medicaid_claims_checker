defmodule MedicaidClaimsCheckerWeb.LeiePanelTest do
  @moduledoc """
  The LEIE controls on the Admin page. No test starts a refresh, which would
  download the real list. Saving settings notifies the app-wide worker, which
  is given this test's sandbox connection, so these tests run one at a time.
  """
  use MedicaidClaimsCheckerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias MedicaidClaimsChecker.{Accounts, AccountsFixtures, Leie, Repo}
  alias MedicaidClaimsChecker.Leie.{Exclusion, RefreshWorker}

  setup %{conn: conn} do
    worker = Process.whereis(RefreshWorker)
    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), worker)

    {:ok, admin} = Accounts.set_user_admin(AccountsFixtures.user_fixture(), true)
    %{conn: log_in_user(conn, admin), worker: worker}
  end

  defp exclusion(key, attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.insert!(
      struct(
        %Exclusion{
          row_key: key,
          exclusion_type: "1128a1",
          exclusion_date: ~D[2020-01-01],
          inserted_at: now,
          updated_at: now
        },
        attrs
      )
    )
  end

  test "shows the panel with its controls", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin")

    assert has_element?(view, "#leie-panel", "LEIE Exclusion List")
    assert has_element?(view, "#leie-panel", "Never refreshed")
    assert has_element?(view, "#leie-refresh-now")
    assert has_element?(view, "#leie-auto-refresh-toggle")
    assert has_element?(view, "#leie-config-form")
  end

  test "counts listed exclusions and those with an NPI, not removed ones", %{conn: conn} do
    exclusion("a", npi: "1234567893")
    exclusion("b", business_name: "ACME")
    exclusion("c", npi: "1234567801", removed_on: ~D[2026-11-01])

    {:ok, view, _html} = live(conn, ~p"/admin")
    assert has_element?(view, "#leie-counts", "2 exclusions, 1 with an NPI")
  end

  test "saves the interval and download URL", %{conn: conn, worker: worker} do
    {:ok, view, _html} = live(conn, ~p"/admin")
    url = "https://example.test/UPDATED.csv"

    view
    |> form("#leie-config-form", %{
      "leie" => %{"interval_seconds" => "604800", "download_url" => url}
    })
    |> render_submit()

    :sys.get_state(worker)
    assert has_element?(view, "[role=alert]", "LEIE settings saved.")
    config = Leie.get_refresh_config()
    assert config.interval_seconds == 604_800
    assert config.download_url == url
  end

  test "turns auto-refresh on and off", %{conn: conn, worker: worker} do
    before = Leie.get_refresh_config().auto_refresh
    {:ok, view, _html} = live(conn, ~p"/admin")

    view |> element("#leie-auto-refresh-toggle") |> render_click()
    :sys.get_state(worker)

    assert Leie.get_refresh_config().auto_refresh == !before
  end

  test "shows a running refresh, then the failure with its reason", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin")

    send(view.pid, {:leie_status, %{status: :running}})
    assert has_element?(view, "#leie-progress", "Loading the LEIE")

    Leie.get_refresh_config()
    |> Leie.RefreshConfig.changeset(%{
      last_status: "failed",
      last_error: "Download failed with HTTP 503"
    })
    |> Repo.update!()

    send(view.pid, {:leie_status, %{status: :failed}})
    refute has_element?(view, "#leie-progress")
    assert has_element?(view, "#leie-panel", "LEIE refresh failed")
    assert has_element?(view, "#leie-panel", "Download failed with HTTP 503")
  end
end
