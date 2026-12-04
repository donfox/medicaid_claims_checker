defmodule MedicaidClaimsCheckerWeb.ReviewLiveTest do
  @moduledoc "The review queue page, /review."
  use MedicaidClaimsCheckerWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias MedicaidClaimsChecker.{AccountsFixtures, Repo, Reviews}
  alias MedicaidClaimsChecker.Claims.{Batch, EdiFile}

  @report %{
    "overallRisk" => "HighRisk",
    "matchedRules" => 1,
    "weightedScore" => 2,
    "results" => [
      %{"resultRuleName" => "suspicious_low_charge", "resultMatched" => true, "resultAction" => %{"tag" => "RequireReview'"}}
    ]
  }

  defp claim(claim_id) do
    batch =
      Repo.insert!(%Batch{batch_id: Ecto.UUID.generate(), source: "manual_upload", file_count: 1, status: "completed"})

    Repo.insert!(%EdiFile{
      batch_id: batch.id,
      filename: "r.json",
      file_path: "ingest://x/r.json",
      status: "evaluated",
      json_output: %{"claim_id" => claim_id, "patient" => %{"last_name" => "SECRET"}},
      evaluation_report: @report
    })
  end

  defp open(user, path \\ ~p"/review") do
    {:ok, view, _html} = live(log_in_user(build_conn(), user), path)
    view
  end

  setup do
    %{ba: AccountsFixtures.user_fixture(), ba2: AccountsFixtures.user_fixture()}
  end

  test "needs a login" do
    assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(build_conn(), ~p"/review")
  end

  test "lists claims with their rules and links to the claim page", %{ba: ba} do
    file = claim("QUEUE01")
    view = open(ba)

    row = element(view, "#queue-claim-#{file.id}")
    assert render(row) =~ "QUEUE01"
    assert render(row) =~ "suspicious_low_charge"
    assert render(row) =~ "No decision yet"
    assert has_element?(view, ~s(#queue-claim-#{file.id} a[href="/claims/#{file.id}"]))
    refute render(view) =~ "SECRET"
  end

  test "shows an empty message when nothing waits", %{ba: ba} do
    view = open(ba)
    assert has_element?(view, "#queue-empty")
  end

  test "a BA takes and releases a claim", %{ba: ba, ba2: ba2} do
    file = claim("QUEUE02")
    view = open(ba)

    view |> element("#take-#{file.id}") |> render_click()
    assert render(element(view, "#queue-claim-#{file.id}")) =~ "You"
    assert has_element?(view, "#release-#{file.id}")
    assert has_element?(view, "#queue-tab-mine", "1")

    other = open(ba2)
    refute has_element?(other, "#take-#{file.id}")
    refute has_element?(other, "#release-#{file.id}")

    view |> element("#release-#{file.id}") |> render_click()
    assert has_element?(view, "#take-#{file.id}")
  end

  test "taking a claim someone just took shows why", %{ba: ba, ba2: ba2} do
    file = claim("QUEUE03")
    view = open(ba)
    {:ok, _} = Reviews.assign(ba2, file.id)

    view |> element("#take-#{file.id}") |> render_click()
    assert has_element?(view, "#queue-error", "Another BA has already taken this claim.")
  end

  test "the tabs and status filter narrow the list", %{ba: ba} do
    taken = claim("QUEUE04")
    free = claim("QUEUE05")
    {:ok, _} = Reviews.assign(ba, taken.id)

    view = open(ba, ~p"/review?assigned=mine")
    assert has_element?(view, "#queue-claim-#{taken.id}")
    refute has_element?(view, "#queue-claim-#{free.id}")

    view |> element("#queue-tab-unassigned") |> render_click()
    assert_patch(view, ~p"/review?assigned=unassigned")
    assert has_element?(view, "#queue-claim-#{free.id}")
    refute has_element?(view, "#queue-claim-#{taken.id}")

    view |> element("#queue-filter") |> render_change(%{state: "open"})
    assert_patch(view, ~p"/review?assigned=unassigned&state=open")
    assert has_element?(view, "#queue-empty")
  end

  test "the top bar links to the queue", %{ba: ba} do
    {:ok, _view, html} = live(log_in_user(build_conn(), ba), ~p"/review")
    assert html =~ ~s(id="review-queue-link")
  end

  test "a claim picked for the random audit sample is listed as one", %{ba: ba} do
    file =
      claim("AUDIT01")
      |> Ecto.Changeset.change(
        evaluation_report: %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []},
        audit_sampled_at: ~U[2026-12-04 15:00:00Z]
      )
      |> Repo.update!()

    view = open(ba)
    assert has_element?(view, "#random-audit-#{file.id}", "Random audit: no rule triggered")
  end

  test "the Why filter shows only random-audit claims, and keeps the tab", %{ba: ba} do
    flagged = claim("FLAG01")

    audit =
      claim("AUDIT02")
      |> Ecto.Changeset.change(
        evaluation_report: %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []},
        audit_sampled_at: ~U[2026-12-04 15:00:00Z]
      )
      |> Repo.update!()

    view = open(ba, ~p"/review?assigned=unassigned")
    view |> element("#queue-filter") |> render_change(%{reason: "random_audit", state: ""})
    assert_patch(view, ~p"/review?assigned=unassigned&reason=random_audit")
    assert has_element?(view, "#queue-claim-#{audit.id}")
    refute has_element?(view, "#queue-claim-#{flagged.id}")
    assert has_element?(view, "#queue-reason option[selected][value=random_audit]")

    # Switching tabs keeps the filter.
    view |> element("#queue-tab-all") |> render_click()
    assert_patch(view, ~p"/review?reason=random_audit")
    refute has_element?(view, "#queue-claim-#{flagged.id}")
  end

  test "an unknown Why value is ignored", %{ba: ba} do
    flagged = claim("FLAG02")
    view = open(ba, ~p"/review?reason=nonsense")
    assert has_element?(view, "#queue-claim-#{flagged.id}")
  end

  describe "Random audit results" do
    test "shows the counts and the claims the rules missed", %{ba: ba} do
      today = DateTime.now!("America/New_York") |> DateTime.to_date()

      file =
        claim("MISS03")
        |> Ecto.Changeset.change(
          evaluation_report: %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []},
          audit_sampled_at: DateTime.utc_now() |> DateTime.truncate(:second)
        )
        |> Repo.update!()

      {:ok, _} =
        Reviews.record_decision(ba, file, %{"outcome" => "problem_confirmed", "note" => "n", "based_on" => ""})

      view = open(ba)
      assert has_element?(view, "#audit-picked", "1")
      assert has_element?(view, "#audit-missed", "1")
      assert has_element?(view, "#audit-rate", "Miss rate: 100.0%")
      assert has_element?(view, "#audit-rate-rough")
      assert has_element?(view, ~s(#audit-miss-#{file.id} a[href="/claims/#{file.id}"]), "MISS03")

      # An earlier range has nothing.
      view
      |> element("#audit-results-form")
      |> render_submit(%{from: Date.to_iso8601(Date.add(today, -400)), to: Date.to_iso8601(Date.add(today, -300))})

      assert has_element?(view, "#audit-picked", "0")
      assert has_element?(view, "#audit-rate", "no miss rate")
    end

    test "a bad range shows what is wrong", %{ba: ba} do
      view = open(ba)
      view |> element("#audit-results-form") |> render_submit(%{from: "2026-12-04", to: "2026-12-01"})
      assert has_element?(view, "#audit-results-error", "The From date is after the To date.")
    end
  end
end
