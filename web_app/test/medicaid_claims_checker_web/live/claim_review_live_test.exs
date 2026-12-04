defmodule MedicaidClaimsCheckerWeb.ClaimReviewLiveTest do
  @moduledoc "Recording decisions and sign-offs on the claim page."
  use MedicaidClaimsCheckerWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias MedicaidClaimsChecker.{AccountsFixtures, Repo, Reviews}
  alias MedicaidClaimsChecker.Audit.Event
  alias MedicaidClaimsChecker.Claims.{Batch, EdiFile}

  @report %{
    "overallRisk" => "HighRisk",
    "matchedRules" => 1,
    "weightedScore" => 2,
    "results" => [
      %{
        "resultRuleName" => "suspicious_low_charge",
        "resultMatched" => true,
        "resultDetails" => "Rule matched",
        "resultAction" => %{"tag" => "RequireReview'"}
      }
    ]
  }

  defp claim(report \\ @report) do
    batch =
      Repo.insert!(%Batch{batch_id: Ecto.UUID.generate(), source: "manual_upload", file_count: 1, status: "completed"})

    Repo.insert!(%EdiFile{
      batch_id: batch.id,
      filename: "r.json",
      file_path: "ingest://x/r.json",
      status: "evaluated",
      json_output: %{"claim_id" => "REV01"},
      evaluation_report: report
    })
  end

  defp open(user, file) do
    {:ok, view, _html} = live(log_in_user(build_conn(), user), ~p"/claims/#{file.id}")
    view
  end

  defp decide(view, params), do: view |> element("#review-form") |> render_submit(%{review: params})

  setup do
    %{ba: AccountsFixtures.user_fixture(), ba2: AccountsFixtures.user_fixture()}
  end

  test "a BA records a decision and sees it in the history", %{ba: ba} do
    file = claim()
    view = open(ba, file)
    assert has_element?(view, "#review-status", "No decision yet.")

    decide(view, %{
      outcome: "legitimate",
      rule_opinions: %{"suspicious_low_charge" => "disagree"},
      note: "Charge matches the fee schedule."
    })

    assert has_element?(view, "#claim-flash", "Decision recorded: Legitimate.")
    assert has_element?(view, "#review-status", "Final: Legitimate")
    assert has_element?(view, "#review-final")
    refute has_element?(view, "#review-form")
    assert has_element?(view, "#review-history", "suspicious_low_charge: disagree")
    assert has_element?(view, "#review-history", "Charge matches the fee schedule.")
    refute has_element?(view, "#review-errors")

    assert [%{user_id: user_id}] = Repo.all(from(e in Event, where: e.action == "claim.decision_recorded"))
    assert user_id == ba.id
  end

  test "a decision with missing answers shows what is missing and keeps the choices", %{ba: ba} do
    file = claim()
    view = open(ba, file)

    decide(view, %{outcome: "needs_more_info", note: ""})

    assert has_element?(view, "#review-errors", "Say whether you agree or disagree with each triggered rule.")
    assert has_element?(view, "#review-errors", "Add a note")
    assert has_element?(view, "#outcome-needs_more_info[checked]")
    assert Reviews.list_for_claim(file.id) == []
  end

  test "a referral is signed off by a second BA, not by the BA who made it", %{ba: ba, ba2: ba2} do
    file = claim()
    view = open(ba, file)

    decide(view, %{
      outcome: "refer_for_investigation",
      rule_opinions: %{"suspicious_low_charge" => "agree"},
      note: "Same pattern on other claims from this provider."
    })

    assert has_element?(view, "#review-status", "waiting for a second BA")
    assert has_element?(view, "#review-own-referral")
    refute has_element?(view, "#sign-off-form")

    view2 = open(ba2, file)
    assert has_element?(view2, "#sign-off-form", "Same pattern on other claims")
    refute has_element?(view2, "#review-form")

    view2 |> element("#sign-off-form") |> render_submit(%{sign_off: %{result: "signed_off"}})

    assert has_element?(view2, "#review-status", "signed off by")
    assert has_element?(view2, "#claim-flash", "Referral signed off.")
  end

  test "returning a referral needs a note, then reopens the claim", %{ba: ba, ba2: ba2} do
    file = claim()
    {:ok, _} =
      Reviews.record_decision(ba, file, %{
        "outcome" => "refer_for_investigation",
        "rule_opinions" => %{"suspicious_low_charge" => "agree"},
        "note" => "Refer.",
        "based_on" => ""
      })

    view2 = open(ba2, file)
    view2 |> element("#sign-off-form") |> render_submit(%{sign_off: %{result: "returned", note: ""}})
    assert has_element?(view2, "#review-errors", "Add a note saying why the referral is returned.")

    view2 |> element("#sign-off-form") |> render_submit(%{sign_off: %{result: "returned", note: "Need records first."}})
    assert has_element?(view2, "#review-status", "the referral was returned")
    assert has_element?(view2, "#review-form")
  end

  test "a decision made over someone else's newer review is refused", %{ba: ba, ba2: ba2} do
    file = claim()
    view = open(ba, file)

    {:ok, _} =
      Reviews.record_decision(ba2, file, %{
        "outcome" => "problem_confirmed",
        "rule_opinions" => %{"suspicious_low_charge" => "agree"},
        "based_on" => ""
      })

    decide(view, %{outcome: "legitimate", rule_opinions: %{"suspicious_low_charge" => "agree"}})

    assert has_element?(view, "#review-errors", "Someone else has reviewed this claim")
    # The page now shows the other BA's decision.
    assert has_element?(view, "#review-status", "Final: Problem confirmed")
    assert length(Reviews.list_for_claim(file.id)) == 1
  end

  test "a clean claim needs no review", %{ba: ba} do
    file = claim(%{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []})
    view = open(ba, file)

    assert has_element?(view, "#review-not-needed")
    refute has_element?(view, "#review-form")
  end

  test "the claim page links to the claim report", %{ba: ba} do
    file = claim()
    view = open(ba, file)
    assert has_element?(view, ~s(#claim-report-link[href="/claims/#{file.id}/report"][target="_blank"]))
  end

  describe "random audit sample" do
    @clean %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []}

    test "a picked clean claim says so and takes a decision", %{ba: ba} do
      file = claim(@clean) |> Ecto.Changeset.change(audit_sampled_at: ~U[2026-12-04 15:00:00Z]) |> Repo.update!()
      view = open(ba, file)

      assert has_element?(view, "#random-audit-note", "Random audit.")
      refute has_element?(view, "#review-not-needed")

      decide(view, %{outcome: "legitimate", note: ""})
      assert has_element?(view, "#review-status", "Final: Legitimate")
      assert [%{reason: "random_audit"}] = Reviews.list_for_claim(file.id)
    end

    test "an unpicked clean claim needs no review", %{ba: ba} do
      view = open(ba, claim(@clean))
      assert has_element?(view, "#review-not-needed", "not picked for the random audit sample")
      refute has_element?(view, "#random-audit-note")
    end
  end

  describe "reopening a final review" do
    test "one BA asks, a second approves, and the decision form comes back", %{ba: ba, ba2: ba2} do
      file = claim()
      view = open(ba, file)

      decide(view, %{outcome: "legitimate", rule_opinions: %{"suspicious_low_charge" => "disagree"}, note: ""})
      assert has_element?(view, "#reopen-form")

      view |> element("#reopen-form") |> render_submit(%{reopen: %{note: ""}})
      assert has_element?(view, "#review-errors", "Add a note saying why")

      view |> element("#reopen-form") |> render_submit(%{reopen: %{note: "Charge was later disputed."}})
      assert has_element?(view, "#review-own-reopen")
      refute has_element?(view, "#reopen-answer-form")
      assert has_element?(view, "#review-history", "Reopening requested")

      view2 = open(ba2, file)
      assert has_element?(view2, "#reopen-answer-form", "Charge was later disputed.")
      view2 |> element("#reopen-answer-form") |> render_submit(%{reopen_answer: %{result: "reopen_approved", note: ""}})

      assert has_element?(view2, "#review-status", "Reopened")
      assert has_element?(view2, "#review-form")
      refute has_element?(view2, "#reopen-form")
    end
  end
end
