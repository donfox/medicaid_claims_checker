defmodule MedicaidClaimsCheckerWeb.FetchSourceLive.BatchUploaderTest do
  @moduledoc "Each uploaded batch records, and Jobs History shows, who uploaded it."
  use MedicaidClaimsCheckerWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias MedicaidClaimsChecker.AccountsFixtures
  alias MedicaidClaimsChecker.Claims
  alias MedicaidClaimsChecker.Claims.Batch
  alias MedicaidClaimsChecker.Repo
  alias MedicaidClaimsChecker.TestData

  setup %{conn: conn} do
    user = AccountsFixtures.user_fixture()
    %{conn: log_in_user(conn, user), user: user}
  end

  defp upload(conn, name, content, type) do
    {:ok, view, _html} = live(conn, ~p"/")

    view
    |> file_input("#manual-upload-form", :manual_files, [%{name: name, content: content, type: type}])
    |> render_upload(name)

    view |> form("#manual-upload-form") |> render_submit()
    view
  end

  # Jobs History opens by itself once evaluation finishes; tests skip
  # evaluation, so this sends the same message the evaluator would.
  defp finish(view, batch_id) do
    send(view.pid, {:batch_completed, %{batch_id: batch_id, summary: %{total: 1}}})
    render(view)
  end

  defp only_batch, do: Repo.one!(from(b in Batch))

  test "a JSON upload records the uploader and Jobs History names them", %{conn: conn, user: user} do
    claim = TestData.read!("json_files/routine_office_visit.json")
    view = upload(conn, "visit.json", claim, "application/json")
    batch = only_batch()

    assert batch.uploaded_by_id == user.id
    assert finish(view, batch.batch_id) =~ "by #{user.email}"
  end

  test "an X12 upload records the uploader", %{conn: conn, user: user} do
    content = TestData.read!("x12_files/three_claims.x12")
    view = upload(conn, "three_claims.x12", content, "text/plain")
    batch = only_batch()

    assert batch.uploaded_by_id == user.id
    assert finish(view, batch.batch_id) =~ "by #{user.email}"
  end

  test "a batch with no uploader (a scheduled fetch) names nobody", %{conn: conn, user: user} do
    claim = Jason.decode!(TestData.read!("json_files/routine_office_visit.json"))

    {:ok, %{batch: batch}} =
      Claims.ingest_batch(%{
        "batch_id" => "sched-test",
        "batch_name" => "Scheduled: test source",
        "source" => "scheduled:test source",
        "claims" => [%{"filename" => "visit.json", "claim" => claim}]
      })

    assert batch.uploaded_by_id == nil

    {:ok, view, _html} = live(conn, ~p"/")
    html = view |> element("button[aria-controls=batch-history-panel]") |> render_click()
    assert html =~ "Scheduled: test source"
    refute html =~ "by #{user.email}"
  end
end
