defmodule MedicaidClaimsChecker.AuditSampleReportTest do
  @moduledoc "The random audit sample's miss-rate report."
  use MedicaidClaimsChecker.DataCase, async: true

  alias MedicaidClaimsChecker.{AccountsFixtures, Repo, Reviews}
  alias MedicaidClaimsChecker.Claims.{Batch, EdiFile}
  alias MedicaidClaimsChecker.Reviews.AuditSampleReport

  @clean %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []}

  defp picked(claim_id, at \\ ~U[2026-12-04 15:00:00Z]) do
    batch =
      Repo.insert!(%Batch{batch_id: Ecto.UUID.generate(), source: "manual_upload", file_count: 1, status: "completed"})

    Repo.insert!(%EdiFile{
      batch_id: batch.id,
      filename: "a.json",
      file_path: "ingest://x/a.json",
      status: "evaluated",
      json_output: %{"claim_id" => claim_id, "patient" => %{"last_name" => "SECRET"}},
      evaluation_report: @clean,
      audit_sampled_at: at
    })
  end

  defp decide(user, file, outcome, note \\ "n") do
    based_on =
      case Reviews.list_for_claim(file.id) do
        [r | _] -> to_string(r.id)
        [] -> ""
      end

    {:ok, review} =
      Reviews.record_decision(user, file, %{"outcome" => outcome, "note" => note, "based_on" => based_on})

    review
  end

  setup do
    %{ba: AccountsFixtures.user_fixture(), ba2: AccountsFixtures.user_fixture()}
  end

  test "counts missed, fine and open claims, and lists the missed ones", %{ba: ba, ba2: ba2} do
    confirmed = picked("MISS01")
    decide(ba, confirmed, "problem_confirmed")

    signed_off = picked("MISS02")
    referral = decide(ba, signed_off, "refer_for_investigation")
    {:ok, _} = Reviews.record_sign_off(ba2, signed_off, %{"referral_id" => "#{referral.id}", "result" => "signed_off"})

    fine = picked("FINE01")
    decide(ba, fine, "legitimate")

    awaiting = picked("OPEN01")
    decide(ba, awaiting, "refer_for_investigation")
    more_info = picked("OPEN02")
    decide(ba, more_info, "needs_more_info")
    _untouched = picked("OPEN03")

    # Picked outside the dates, or never picked: not counted.
    decide(ba, picked("OLD01", ~U[2026-11-01 15:00:00Z]), "problem_confirmed")

    r = AuditSampleReport.summary(~D[2026-12-01], ~D[2026-12-04])

    assert %{picked: 6, decided: 3, missed: 2, fine: 1, open: 3} = r
    assert_in_delta r.rate, 2 / 3, 0.0001
    {low, high} = r.range
    assert low < 2 / 3 and high > 2 / 3 and low >= 0 and high <= 1
    assert r.misses |> Enum.map(& &1.claim_id) |> Enum.sort() == ["MISS01", "MISS02"]
    assert Enum.find(r.misses, &(&1.claim_id == "MISS02")).outcome == "refer_for_investigation"
  end

  test "a day is an Eastern day" do
    # 03:00 UTC on Dec 5 is still Dec 4 in New York.
    picked("LATE01", ~U[2026-12-05 03:00:00Z])
    assert AuditSampleReport.summary(~D[2026-12-04], ~D[2026-12-04]).picked == 1
    assert AuditSampleReport.summary(~D[2026-12-05], ~D[2026-12-05]).picked == 0
  end

  test "nothing decided gives no rate" do
    picked("OPEN04")
    assert %{picked: 1, decided: 0, rate: nil, range: nil, misses: []} =
             AuditSampleReport.summary(~D[2026-12-04], ~D[2026-12-04])
  end

  test "the Wilson range: known values, and 0 of n is not a flat 0%" do
    {low, high} = AuditSampleReport.wilson(5, 100)
    assert_in_delta low, 0.0215, 0.0005
    assert_in_delta high, 0.1118, 0.0005

    {low, high} = AuditSampleReport.wilson(0, 20)
    assert low == 0.0
    assert_in_delta high, 0.161, 0.001
  end
end
