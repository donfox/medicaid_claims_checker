defmodule MedicaidClaimsCheckerWeb.DecisionsExportControllerTest do
  @moduledoc "Downloading the decisions report, /reviews/decisions.csv."
  use MedicaidClaimsCheckerWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias MedicaidClaimsChecker.{AccountsFixtures, Repo}
  alias MedicaidClaimsChecker.Audit.Event

  setup do
    %{ba: AccountsFixtures.user_fixture()}
  end

  test "needs a login" do
    conn = get(build_conn(), ~p"/reviews/decisions.csv?from=2026-11-01&to=2026-11-30")
    assert redirected_to(conn) == ~p"/users/log-in"
  end

  test "downloads a CSV and records the export", %{ba: ba} do
    conn = get(log_in_user(build_conn(), ba), ~p"/reviews/decisions.csv?from=2026-11-01&to=2026-11-30")

    assert response(conn, 200) =~ "review_id,recorded_at_utc"
    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/csv"
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ ~s(attachment; filename="decisions_2026-11-01_to_2026-11-30.csv")
    assert get_resp_header(conn, "cache-control") == ["no-store"]

    assert [%Event{user_id: user_id, details: details}] =
             Repo.all(from(e in Event, where: e.action == "reviews.exported"))

    assert user_id == ba.id
    assert details == %{"from" => "2026-11-01", "to" => "2026-11-30", "rows" => 0}
  end

  test "a bad range goes back to the queue with the reason and records nothing", %{ba: ba} do
    conn = get(log_in_user(build_conn(), ba), ~p"/reviews/decisions.csv?from=2026-12-01&to=2026-11-01")
    assert redirected_to(conn) == ~p"/review"
    assert Phoenix.Flash.get(conn.assigns.flash, :error) == "Decisions report: The From date is after the To date."
    assert Repo.aggregate(from(e in Event, where: e.action == "reviews.exported"), :count) == 0
  end

  test "the review queue page has the export form", %{ba: ba} do
    {:ok, view, _html} = live(log_in_user(build_conn(), ba), ~p"/review")
    assert has_element?(view, ~s(#decisions-export-form[action="/reviews/decisions.csv"][method="get"]))
    assert has_element?(view, "#export-from")
    assert has_element?(view, "#export-to")
  end
end
