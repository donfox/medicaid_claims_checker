defmodule MedicaidClaimsChecker.ReviewsTest do
  use MedicaidClaimsChecker.DataCase, async: true

  import Ecto.Query

  alias MedicaidClaimsChecker.{AccountsFixtures, Repo, Reviews}
  alias MedicaidClaimsChecker.Audit.Event
  alias MedicaidClaimsChecker.Claims.{Batch, EdiFile}
  alias MedicaidClaimsChecker.Reviews.Review

  @flagged_report %{
    "overallRisk" => "HighRisk",
    "matchedRules" => 2,
    "weightedScore" => 4,
    "results" => [
      %{"resultRuleName" => "rule_a", "resultMatched" => true, "resultAction" => %{"tag" => "RequireReview'"}},
      %{"resultRuleName" => "rule_b", "resultMatched" => true, "resultAction" => %{"tag" => "RejectClaim'"}},
      %{"resultRuleName" => "rule_c", "resultMatched" => false}
    ]
  }

  @clean_report %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []}

  defp claim(attrs \\ %{}) do
    batch =
      Repo.insert!(%Batch{batch_id: Ecto.UUID.generate(), source: "manual_upload", file_count: 1, status: "completed"})

    Repo.insert!(
      struct(
        %EdiFile{
          batch_id: batch.id,
          filename: "c.json",
          file_path: "ingest://x/c.json",
          status: "evaluated",
          json_output: %{"claim_id" => "R1"},
          evaluation_report: @flagged_report
        },
        attrs
      )
    )
  end

  @agree_all %{"rule_a" => "agree", "rule_b" => "agree"}

  defp decide(user, file, params) do
    Reviews.record_decision(user, file, Map.merge(%{"based_on" => newest(file), "rule_opinions" => @agree_all}, params))
  end

  defp newest(file) do
    case Reviews.list_for_claim(file.id) do
      [r | _] -> to_string(r.id)
      [] -> ""
    end
  end

  defp status(file), do: file.id |> Reviews.list_for_claim() |> Reviews.status()

  setup do
    %{ba: AccountsFixtures.user_fixture(), ba2: AccountsFixtures.user_fixture()}
  end

  describe "review_reason/1" do
    test "flagged, not assessed, or not reviewable" do
      assert Reviews.review_reason(claim()) == {:ok, "flagged"}
      assert Reviews.review_reason(claim(%{status: "not_assessed", evaluation_report: nil})) == {:ok, "not_assessed"}
      assert Reviews.review_reason(claim(%{evaluation_report: @clean_report})) == :not_reviewable
      assert Reviews.review_reason(claim(%{status: "translated", evaluation_report: nil})) == :not_reviewable
    end
  end

  describe "record_decision/3" do
    test "saves the outcome, opinions, reason and findings snapshot, and audits it without the note", %{ba: ba} do
      file = claim()

      assert {:ok, review} =
               decide(ba, file, %{
                 "outcome" => "legitimate",
                 "rule_opinions" => %{"rule_a" => "agree", "rule_b" => "disagree", "rule_c" => "agree"},
                 "note" => "  Member ALEX called; service confirmed.  "
               })

      assert review.kind == "decision"
      assert review.reason == "flagged"
      assert review.user_id == ba.id
      # Only triggered rules are kept.
      assert review.rule_opinions == %{"rule_a" => "agree", "rule_b" => "disagree"}
      assert review.note == "Member ALEX called; service confirmed."
      assert %{"findings" => %{risk: "HighRisk"}} = review.snapshot
      assert %{state: :final} = status(file)

      [event] = Repo.all(from(e in Event, where: e.action == "claim.decision_recorded"))
      assert event.user_id == ba.id
      assert {event.target_type, event.target_id} == {"claim", to_string(file.id)}
      assert event.details == %{"review_id" => review.id, "outcome" => "legitimate", "reason" => "flagged"}
      refute inspect(event) =~ "ALEX"
    end

    test "needs an outcome and an opinion on every triggered rule", %{ba: ba} do
      file = claim()

      assert {:error, errors} = decide(ba, file, %{"outcome" => "", "rule_opinions" => %{"rule_a" => "agree"}})
      assert "Choose an outcome." in errors
      assert "Say whether you agree or disagree with each triggered rule." in errors
      assert Reviews.list_for_claim(file.id) == []
    end

    test "needs a note for needs more information and for a referral", %{ba: ba} do
      file = claim()

      for outcome <- ["needs_more_info", "refer_for_investigation"] do
        assert {:error, [message]} = decide(ba, file, %{"outcome" => outcome, "note" => "   "})
        assert message =~ "Add a note"
      end
    end

    test "refuses a claim that does not need review", %{ba: ba} do
      file = claim(%{evaluation_report: @clean_report})

      assert {:error, ["This claim does not need a review."]} =
               decide(ba, file, %{"outcome" => "legitimate", "rule_opinions" => %{}})
    end

    test "a not-assessed claim has no rules to give opinions on", %{ba: ba} do
      file = claim(%{status: "not_assessed", evaluation_report: nil})

      assert {:ok, review} = decide(ba, file, %{"outcome" => "problem_confirmed", "rule_opinions" => %{}})
      assert review.reason == "not_assessed"
    end

    test "refuses a decision made without seeing a newer review", %{ba: ba, ba2: ba2} do
      file = claim()
      {:ok, _} = decide(ba, file, %{"outcome" => "needs_more_info", "note" => "Asked the provider."})

      assert {:error, [message]} =
               Reviews.record_decision(ba2, file, %{
                 "outcome" => "legitimate",
                 "rule_opinions" => @agree_all,
                 "based_on" => ""
               })

      assert message =~ "Someone else has reviewed this claim"
      assert {:ok, _} = decide(ba2, file, %{"outcome" => "legitimate"})
    end

    test "a changed decision is a new row and the newest counts", %{ba: ba, ba2: ba2} do
      file = claim()
      {:ok, _} = decide(ba, file, %{"outcome" => "needs_more_info", "note" => "Waiting on records."})
      assert %{state: :open} = status(file)

      {:ok, _} = decide(ba2, file, %{"outcome" => "problem_confirmed"})
      assert %{state: :final, decision: %{outcome: "problem_confirmed"}} = status(file)
      assert length(Reviews.list_for_claim(file.id)) == 2
    end
  end

  describe "a final review" do
    test "takes no new decision, from the same BA or another", %{ba: ba, ba2: ba2} do
      file = claim()
      {:ok, _} = decide(ba, file, %{"outcome" => "legitimate"})

      for user <- [ba, ba2] do
        assert {:error, ["This claim's review is final. Ask to reopen it to change it."]} =
                 decide(user, file, %{"outcome" => "problem_confirmed"})
      end

      assert [%{outcome: "legitimate"}] = Reviews.list_for_claim(file.id)
    end

    test "a signed-off referral cannot be undone by one BA", %{ba: ba, ba2: ba2} do
      file = claim()
      {:ok, referral} = decide(ba, file, %{"outcome" => "refer_for_investigation", "note" => "Pattern."})
      {:ok, _} = Reviews.record_sign_off(ba2, file, %{"referral_id" => "#{referral.id}", "result" => "signed_off"})

      for user <- [ba, ba2] do
        assert {:error, [message]} = decide(user, file, %{"outcome" => "legitimate"})
        assert message =~ "final"
      end

      assert %{state: :final, decision: %{outcome: "refer_for_investigation"}} = status(file)
    end
  end

  describe "referrals and sign-off" do
    setup %{ba: ba} do
      file = claim()
      {:ok, referral} = decide(ba, file, %{"outcome" => "refer_for_investigation", "note" => "Pattern across claims."})
      %{claim: file, referral: referral}
    end

    test "a referral waits for a second BA", %{claim: file, referral: referral} do
      assert %{state: :awaiting_sign_off, decision: %{id: id}} = status(file)
      assert id == referral.id
    end

    test "the BA who referred cannot sign it off", %{ba: ba, claim: file, referral: referral} do
      assert {:error, ["Another BA must sign off your referral."]} =
               Reviews.record_sign_off(ba, file, %{"referral_id" => "#{referral.id}", "result" => "signed_off"})
    end

    test "a second BA signs it off once, and it becomes final", %{ba2: ba2, claim: file, referral: referral} do
      params = %{"referral_id" => "#{referral.id}", "result" => "signed_off"}

      assert {:ok, sign_off} = Reviews.record_sign_off(ba2, file, params)
      assert sign_off.confirms_review_id == referral.id
      assert sign_off.reason == "flagged"
      assert %{state: :final, sign_off: %{id: id}} = status(file)
      assert id == sign_off.id

      third = AccountsFixtures.user_fixture()
      assert {:error, [message]} = Reviews.record_sign_off(third, file, params)
      assert message =~ "no referral waiting"

      assert [%{details: %{"referral_id" => rid}}] =
               Repo.all(from(e in Event, where: e.action == "claim.referral_signed_off"))

      assert rid == referral.id
    end

    test "the database allows one sign-off per referral", %{ba2: ba2, claim: file, referral: referral} do
      {:ok, _} = Reviews.record_sign_off(ba2, file, %{"referral_id" => "#{referral.id}", "result" => "signed_off"})

      attrs = %{
        edi_file_id: file.id,
        user_id: ba2.id,
        kind: "sign_off",
        outcome: "returned",
        reason: "flagged",
        confirms_review_id: referral.id
      }

      assert {:error, changeset} = %Review{} |> Review.changeset(attrs) |> Repo.insert()
      assert {"has already been answered", _} = changeset.errors[:confirms_review_id]
    end

    test "returning needs a note and reopens the claim", %{ba: ba, ba2: ba2, claim: file, referral: referral} do
      params = %{"referral_id" => "#{referral.id}", "result" => "returned"}

      assert {:error, [message]} = Reviews.record_sign_off(ba2, file, params)
      assert message =~ "Add a note"

      assert {:ok, _} = Reviews.record_sign_off(ba2, file, Map.put(params, "note", "Not enough evidence yet."))
      assert %{state: :returned} = status(file)

      assert {:ok, _} = decide(ba, file, %{"outcome" => "legitimate"})
      assert %{state: :final, decision: %{outcome: "legitimate"}} = status(file)
    end

    test "a referral replaced by a newer decision can no longer be signed off",
         %{ba: ba, ba2: ba2, claim: file, referral: referral} do
      {:ok, _} = decide(ba, file, %{"outcome" => "legitimate"})

      assert {:error, [message]} =
               Reviews.record_sign_off(ba2, file, %{"referral_id" => "#{referral.id}", "result" => "signed_off"})

      assert message =~ "no referral waiting"
    end
  end

  test "rows cannot be changed or deleted", %{ba: ba} do
    file = claim()
    {:ok, review} = decide(ba, file, %{"outcome" => "legitimate"})

    assert_raise Postgrex.Error, ~r/cannot be changed or deleted/, fn ->
      review |> Ecto.Changeset.change(outcome: "problem_confirmed") |> Repo.update()
    end
  end

  test "rows cannot be deleted", %{ba: ba} do
    file = claim()
    {:ok, review} = decide(ba, file, %{"outcome" => "legitimate"})
    assert_raise Postgrex.Error, ~r/cannot be changed or deleted/, fn -> Repo.delete(review) end
  end

  describe "reopening a final review" do
    setup %{ba: ba} do
      file = claim()
      {:ok, final} = decide(ba, file, %{"outcome" => "legitimate"})
      %{claim: file, final: final}
    end

    defp ask(user, file, note \\ "Provider later found billing for services not given."),
      do: Reviews.request_reopen(user, file, %{"note" => note, "based_on" => newest(file)})

    defp answer(user, file, request, result, note \\ nil),
      do: Reviews.record_reopen_sign_off(user, file, %{"reopen_id" => "#{request.id}", "result" => result, "note" => note})

    test "a request needs a note, and leaves the review final until a second BA answers",
         %{ba: ba, claim: file, final: final} do
      assert {:error, [message]} = ask(ba, file, " ")
      assert message =~ "Add a note"

      assert {:ok, request} = ask(ba, file)
      assert request.kind == "reopen"
      assert request.confirms_review_id == final.id
      assert request.reason == "flagged"
      assert %{state: :reopen_requested, final: %{state: :final}} = status(file)

      # Still no new decision, and no second request while one waits.
      assert {:error, [msg]} = decide(ba, file, %{"outcome" => "problem_confirmed"})
      assert msg =~ "waiting for a second BA"
      assert {:error, [msg]} = ask(ba, file)
      assert msg =~ "Only a final review"
    end

    test "the BA who asked cannot answer; a second BA approves, and a new decision closes it",
         %{ba: ba, ba2: ba2, claim: file} do
      {:ok, request} = ask(ba, file)

      assert {:error, ["Another BA must answer your request to reopen."]} = answer(ba, file, request, "reopen_approved")

      assert {:ok, approval} = answer(ba2, file, request, "reopen_approved")
      assert approval.kind == "reopen_sign_off"
      assert approval.confirms_review_id == request.id
      assert %{state: :reopened} = status(file)

      # Only one answer per request.
      third = AccountsFixtures.user_fixture()
      assert {:error, [msg]} = answer(third, file, request, "reopen_refused", "no")
      assert msg =~ "no request to reopen"

      assert {:ok, _} = decide(ba, file, %{"outcome" => "problem_confirmed"})
      assert %{state: :final, decision: %{outcome: "problem_confirmed"}} = status(file)

      actions =
        Repo.all(from(e in Event, where: e.action in ["claim.reopen_requested", "claim.reopen_approved"], select: {e.action, e.details}))

      assert {"claim.reopen_requested", %{"final_review_id" => _}} = List.keyfind(actions, "claim.reopen_requested", 0)
      assert {"claim.reopen_approved", %{"reopen_id" => rid}} = List.keyfind(actions, "claim.reopen_approved", 0)
      assert rid == request.id
    end

    test "refusing needs a note and leaves the review final; it can be asked again",
         %{ba: ba, ba2: ba2, claim: file} do
      {:ok, request} = ask(ba, file)
      assert {:error, [msg]} = answer(ba2, file, request, "reopen_refused")
      assert msg =~ "Add a note"

      assert {:ok, _} = answer(ba2, file, request, "reopen_refused", "The original decision stands.")
      assert %{state: :final, decision: %{outcome: "legitimate"}} = status(file)

      assert {:ok, second} = ask(ba, file, "New evidence.")
      assert second.id != request.id
      assert %{state: :reopen_requested} = status(file)
    end

    test "a signed-off referral can be reopened, pointing at its sign-off", %{ba: ba, ba2: ba2} do
      file = claim()
      {:ok, referral} = decide(ba, file, %{"outcome" => "refer_for_investigation", "note" => "Pattern."})
      {:ok, sign_off} = Reviews.record_sign_off(ba2, file, %{"referral_id" => "#{referral.id}", "result" => "signed_off"})

      {:ok, request} = ask(ba2, file)
      assert request.confirms_review_id == sign_off.id
      {:ok, _} = answer(ba, file, request, "reopen_approved")
      assert {:ok, _} = decide(ba, file, %{"outcome" => "legitimate"})
      assert %{state: :final, decision: %{outcome: "legitimate"}} = status(file)
    end

    test "only a final review can be reopened", %{ba: ba} do
      open = claim()
      assert {:error, [msg]} = ask(ba, open)
      assert msg =~ "Only a final review"
    end
  end
end
