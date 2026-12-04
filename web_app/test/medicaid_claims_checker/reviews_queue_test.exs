defmodule MedicaidClaimsChecker.ReviewsQueueTest do
  @moduledoc "The review queue: which claims it lists, its filters, and taking and releasing claims."
  use MedicaidClaimsChecker.DataCase, async: true

  import Ecto.Query

  alias MedicaidClaimsChecker.{AccountsFixtures, Repo, Reviews}
  alias MedicaidClaimsChecker.Audit.Event
  alias MedicaidClaimsChecker.Claims.{Batch, EdiFile}

  defp report(risk, rules) do
    %{
      "overallRisk" => risk,
      "matchedRules" => length(rules),
      "weightedScore" => length(rules) * 2,
      "results" =>
        Enum.map(rules, &%{"resultRuleName" => &1, "resultMatched" => true, "resultAction" => %{"tag" => "RequireReview'"}})
    }
  end

  defp claim(attrs) do
    batch =
      Repo.insert!(%Batch{batch_id: Ecto.UUID.generate(), source: "manual_upload", file_count: 1, status: "completed"})

    Repo.insert!(
      struct(
        %EdiFile{
          batch_id: batch.id,
          filename: "q.json",
          file_path: "ingest://x/q.json",
          status: "evaluated",
          json_output: %{"claim_id" => "Q1", "patient" => %{"last_name" => "SECRET"}},
          evaluation_report: report("HighRisk", ["rule_a"])
        },
        attrs
      )
    )
  end

  defp decide(user, file, outcome, note \\ "n") do
    based_on =
      case Reviews.list_for_claim(file.id) do
        [r | _] -> to_string(r.id)
        [] -> ""
      end

    rules = file.evaluation_report |> Map.get("results", []) |> Map.new(&{&1["resultRuleName"], "agree"})

    {:ok, review} =
      Reviews.record_decision(user, file, %{
        "outcome" => outcome,
        "rule_opinions" => rules,
        "note" => note,
        "based_on" => based_on
      })

    review
  end

  defp ids(user, opts \\ []), do: Reviews.list_queue(user, opts).entries |> Enum.map(& &1.id)

  setup do
    %{ba: AccountsFixtures.user_fixture(), ba2: AccountsFixtures.user_fixture()}
  end

  describe "list_queue/2" do
    test "lists flagged and not-assessed claims, not clean or unevaluated ones", %{ba: ba} do
      flagged = claim(%{})
      not_assessed = claim(%{status: "not_assessed", evaluation_report: nil})
      _clean = claim(%{evaluation_report: %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []}})
      _translated = claim(%{status: "translated", evaluation_report: nil})

      assert Enum.sort(ids(ba)) == Enum.sort([flagged.id, not_assessed.id])

      entries = Reviews.list_queue(ba).entries
      assert Enum.find(entries, &(&1.id == not_assessed.id)).reason == "not_assessed"
      flagged_entry = Enum.find(entries, &(&1.id == flagged.id))
      assert flagged_entry.reason == "flagged"
      assert flagged_entry.claim_id == "Q1"
      assert flagged_entry.state == :none
    end

    test "never reads member details from the stored claim", %{ba: ba} do
      claim(%{})
      [entry] = Reviews.list_queue(ba).entries
      refute inspect(entry) =~ "SECRET"
    end

    test "drops claims with a final decision and keeps open ones", %{ba: ba, ba2: ba2} do
      legit = claim(%{})
      decide(ba, legit, "legitimate")
      confirmed = claim(%{})
      decide(ba, confirmed, "problem_confirmed")
      more_info = claim(%{})
      decide(ba, more_info, "needs_more_info")
      referred = claim(%{})
      decide(ba, referred, "refer_for_investigation")
      signed = claim(%{})
      referral = decide(ba, signed, "refer_for_investigation")
      {:ok, _} = Reviews.record_sign_off(ba2, signed, %{"referral_id" => referral.id, "result" => "signed_off"})
      returned = claim(%{})
      referral2 = decide(ba, returned, "refer_for_investigation")
      {:ok, _} = Reviews.record_sign_off(ba2, returned, %{"referral_id" => referral2.id, "result" => "returned", "note" => "no"})

      states = Reviews.list_queue(ba).entries |> Map.new(&{&1.id, &1.state})
      assert states == %{more_info.id => :open, referred.id => :awaiting_sign_off, returned.id => :returned}
    end

    test "a changed decision counts, not the first one", %{ba: ba} do
      file = claim(%{})
      decide(ba, file, "needs_more_info")
      assert ids(ba) == [file.id]
      decide(ba, file, "legitimate")
      assert ids(ba) == []
    end

    test "filters by review status", %{ba: ba} do
      fresh = claim(%{})
      open = claim(%{})
      decide(ba, open, "needs_more_info")
      referred = claim(%{})
      decide(ba, referred, "refer_for_investigation")

      assert ids(ba, state: "none") == [fresh.id]
      assert ids(ba, state: "open") == [open.id]
      assert ids(ba, state: "awaiting_sign_off") == [referred.id]
      assert ids(ba, state: "returned") == []
    end

    test "orders by risk, then oldest first", %{ba: ba} do
      high_old = claim(%{})
      critical = claim(%{evaluation_report: report("CriticalRisk", ["rule_a"])})
      high_new = claim(%{})
      medium = claim(%{evaluation_report: report("MediumRisk", ["rule_a"])})
      not_assessed = claim(%{status: "not_assessed", evaluation_report: nil})

      Repo.update_all(from(b in Batch, where: b.id == ^high_old.batch_id), set: [inserted_at: ~U[2026-01-01 00:00:00Z]])

      assert ids(ba) == [critical.id, high_old.id, high_new.id, medium.id, not_assessed.id]
    end

    test "limits the entries but counts them all", %{ba: ba} do
      for _ <- 1..3, do: claim(%{})
      queue = Reviews.list_queue(ba, limit: 2)
      assert length(queue.entries) == 2
      assert queue.total == 3
    end
  end

  describe "assign/2 and release/2" do
    test "a BA takes a claim, others see it, and it filters by assignment", %{ba: ba, ba2: ba2} do
      mine = claim(%{})
      other = claim(%{})

      assert {:ok, _} = Reviews.assign(ba, mine.id)

      assert ids(ba, assigned: "mine") == [mine.id]
      assert ids(ba, assigned: "unassigned") == [other.id]
      assert ids(ba2, assigned: "mine") == []
      assert Reviews.queue_counts(ba) == %{all: 2, mine: 1, unassigned: 1}

      entry = Enum.find(Reviews.list_queue(ba2).entries, &(&1.id == mine.id))
      assert entry.assignee.id == ba.id
    end

    test "a claim someone has cannot be taken again", %{ba: ba, ba2: ba2} do
      file = claim(%{})
      {:ok, _} = Reviews.assign(ba, file.id)

      assert Reviews.assign(ba2, file.id) == {:error, "Another BA has already taken this claim."}
      assert Reviews.assign(ba, file.id) == {:error, "You already have this claim."}
    end

    test "only claims in the queue can be taken", %{ba: ba} do
      clean = claim(%{evaluation_report: %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []}})
      decided = claim(%{})
      decide(ba, decided, "legitimate")

      assert Reviews.assign(ba, clean.id) == {:error, "This claim no longer needs a review."}
      assert Reviews.assign(ba, decided.id) == {:error, "This claim no longer needs a review."}
      assert Reviews.assign(ba, -1) == {:error, "This claim no longer needs a review."}
    end

    test "only the BA who has a claim can release it", %{ba: ba, ba2: ba2} do
      file = claim(%{})
      {:ok, _} = Reviews.assign(ba, file.id)

      assert {:error, _} = Reviews.release(ba2, file.id)
      assert Reviews.release(ba, file.id) == :ok
      assert ids(ba, assigned: "unassigned") == [file.id]
      assert {:error, _} = Reviews.release(ba, file.id)
    end

    test "taking and releasing are written to the audit log", %{ba: ba} do
      file = claim(%{})
      {:ok, _} = Reviews.assign(ba, file.id)
      :ok = Reviews.release(ba, file.id)

      actions =
        Repo.all(
          from(e in Event,
            where: e.target_type == "claim" and e.target_id == ^to_string(file.id),
            order_by: e.id,
            select: {e.action, e.user_id}
          )
        )

      assert actions == [{"claim.assigned", ba.id}, {"claim.released", ba.id}]
    end
  end

  describe "random audit sample" do
    @clean %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []}

    test "a clean claim picked for the sample is listed as a random audit; an unpicked one is not", %{ba: ba} do
      picked = claim(%{evaluation_report: @clean, audit_sampled_at: ~U[2026-12-04 12:00:00Z]})
      _unpicked = claim(%{evaluation_report: @clean})

      assert [entry] = Reviews.list_queue(ba).entries
      assert entry.id == picked.id
      assert entry.reason == "random_audit"
      assert Reviews.review_reason(picked) == {:ok, "random_audit"}
    end

    test "a BA decides on it like any claim, with reason random_audit, and a final decision ends it", %{ba: ba} do
      picked = claim(%{evaluation_report: @clean, audit_sampled_at: ~U[2026-12-04 12:00:00Z]})
      {:ok, _} = Reviews.assign(ba, picked.id)

      review = decide(ba, picked, "problem_confirmed", "Billed for a visit on a day the clinic was closed.")
      assert review.reason == "random_audit"
      assert review.rule_opinions == %{}
      assert ids(ba) == []

      [event] = Repo.all(from(e in Event, where: e.action == "claim.decision_recorded"))
      assert event.details["reason"] == "random_audit"
    end
  end

  describe "the sample's percentage" do
    test "defaults to the configured percentage (0 in tests) until an admin sets one" do
      assert Decimal.equal?(Reviews.audit_sample_percent(), 0)
    end

    test "is saved with two decimals, between 0 and 100" do
      assert {:ok, percent} = Reviews.set_audit_sample_percent("2.5")
      assert Decimal.equal?(percent, Decimal.new("2.5"))
      assert Decimal.equal?(Reviews.audit_sample_percent(), Decimal.new("2.5"))

      assert {:ok, rounded} = Reviews.set_audit_sample_percent("0.125")
      assert Decimal.equal?(rounded, Decimal.new("0.13"))

      for bad <- ["", "abc", "-1", "100.01"] do
        assert {:error, "Enter a percentage between 0 and 100."} = Reviews.set_audit_sample_percent(bad)
      end

      assert Decimal.equal?(Reviews.audit_sample_percent(), Decimal.new("0.13"))
    end

    test "does not change registration" do
      {:ok, _} = MedicaidClaimsChecker.Accounts.set_registration_open(true)
      {:ok, _} = Reviews.set_audit_sample_percent("5")
      assert MedicaidClaimsChecker.Accounts.registration_open?()
    end

    test "pick_for_audit? never picks at 0% and always at 100%" do
      refute Enum.any?(1..200, fn _ -> Reviews.pick_for_audit?(Decimal.new(0)) end)
      assert Enum.all?(1..200, fn _ -> Reviews.pick_for_audit?(Decimal.new(100)) end)
    end
  end

  describe "the :reason filter" do
    test "narrows the queue to flagged, not assessed or random-audit claims", %{ba: ba} do
      flagged = claim(%{})
      not_assessed = claim(%{status: "not_assessed", evaluation_report: nil})

      audit =
        claim(%{
          evaluation_report: %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []},
          audit_sampled_at: ~U[2026-12-04 12:00:00Z]
        })

      assert ids(ba, reason: "flagged") == [flagged.id]
      assert ids(ba, reason: "not_assessed") == [not_assessed.id]
      assert ids(ba, reason: "random_audit") == [audit.id]
      assert Enum.sort(ids(ba)) == Enum.sort([flagged.id, not_assessed.id, audit.id])
      assert Reviews.list_queue(ba, reason: "random_audit").total == 1
    end
  end

  describe "reopening in the queue" do
    test "a requested reopening is listed for a second BA; approved, it stays until a new decision",
         %{ba: ba, ba2: ba2} do
      file = claim(%{})
      decide(ba, file, "legitimate")
      assert ids(ba) == []

      {:ok, request} = Reviews.request_reopen(ba, file, %{"note" => "why", "based_on" => to_string(List.first(Reviews.list_for_claim(file.id)).id)})
      assert [entry] = Reviews.list_queue(ba2).entries
      assert entry.state == :reopen_requested
      assert entry.reopen_user_id == ba.id
      assert ids(ba2, state: "reopen_requested") == [file.id]

      {:ok, _} = Reviews.record_reopen_sign_off(ba2, file, %{"reopen_id" => "#{request.id}", "result" => "reopen_approved"})
      assert [%{state: :reopened}] = Reviews.list_queue(ba).entries
      assert ids(ba, state: "reopened") == [file.id]

      decide(ba, file, "problem_confirmed")
      assert ids(ba) == []
    end

    test "a refused reopening leaves the claim out of the queue", %{ba: ba, ba2: ba2} do
      file = claim(%{})
      decide(ba, file, "legitimate")
      {:ok, request} = Reviews.request_reopen(ba, file, %{"note" => "why", "based_on" => to_string(List.first(Reviews.list_for_claim(file.id)).id)})
      {:ok, _} = Reviews.record_reopen_sign_off(ba2, file, %{"reopen_id" => "#{request.id}", "result" => "reopen_refused", "note" => "stands"})
      assert ids(ba) == []
    end
  end
end
