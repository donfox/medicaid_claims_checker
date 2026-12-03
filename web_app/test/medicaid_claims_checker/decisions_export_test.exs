defmodule MedicaidClaimsChecker.DecisionsExportTest do
  @moduledoc "The decisions report CSV: rows, columns, date range and formula neutralizing."
  use MedicaidClaimsChecker.DataCase, async: true

  import Ecto.Query

  alias MedicaidClaimsChecker.{AccountsFixtures, Repo, Reviews}
  alias MedicaidClaimsChecker.Claims.{Batch, EdiFile}
  alias MedicaidClaimsChecker.Reviews.{DecisionsExport, Review}

  @report %{
    "overallRisk" => "HighRisk",
    "matchedRules" => 2,
    "weightedScore" => 4,
    "results" => [
      %{"resultRuleName" => "rule_a", "resultMatched" => true, "resultAction" => %{"tag" => "RequireReview'"}},
      %{"resultRuleName" => "rule_b", "resultMatched" => true, "resultAction" => %{"tag" => "RejectClaim'"}}
    ]
  }

  defp claim do
    batch =
      Repo.insert!(%Batch{
        batch_id: Ecto.UUID.generate(),
        batch_name: "Export batch",
        source: "manual_upload",
        file_count: 1,
        status: "completed"
      })

    Repo.insert!(%EdiFile{
      batch_id: batch.id,
      filename: "x.json",
      file_path: "ingest://x/x.json",
      status: "evaluated",
      json_output: %{"claim_id" => "EXP01", "patient" => %{"name" => %{"last" => "SECRETNAME"}}},
      evaluation_report: @report
    })
  end

  defp decide(user, file, outcome, note) do
    based_on =
      case Reviews.list_for_claim(file.id) do
        [r | _] -> to_string(r.id)
        [] -> ""
      end

    {:ok, review} =
      Reviews.record_decision(user, file, %{
        "outcome" => outcome,
        "rule_opinions" => %{"rule_a" => "agree", "rule_b" => "disagree"},
        "note" => note,
        "based_on" => based_on
      })

    review
  end

  # A review recorded at a set time: inserted directly, since rows can't be
  # changed afterwards.
  defp review_at(user, file, at) do
    Repo.insert!(%Review{
      edi_file_id: file.id,
      user_id: user.id,
      kind: "decision",
      outcome: "legitimate",
      reason: "flagged",
      inserted_at: at
    })
  end

  defp parse({csv, _count}), do: csv |> IO.iodata_to_binary() |> NimbleCSV.RFC4180.parse_string(skip_headers: false)

  defp today, do: DateTime.now!("America/New_York") |> DateTime.to_date()

  setup do
    ba = AccountsFixtures.user_fixture()
    {:ok, ba} = ba |> Ecto.Changeset.change(first_name: "Pat", last_name: "Analyst") |> Repo.update()
    %{ba: ba, ba2: AccountsFixtures.user_fixture()}
  end

  describe "cell/1" do
    test "neutralizes cells a spreadsheet would run as formulas" do
      assert DecisionsExport.cell("=HYPERLINK(\"x\")") == "'=HYPERLINK(\"x\")"
      assert DecisionsExport.cell("+1") == "'+1"
      assert DecisionsExport.cell("-2+3") == "'-2+3"
      assert DecisionsExport.cell("@SUM(A1)") == "'@SUM(A1)"
      assert DecisionsExport.cell("\tx") == "'\tx"
      assert DecisionsExport.cell("\rx") == "'\rx"
      assert DecisionsExport.cell("plain = text") == "plain = text"
      assert DecisionsExport.cell(nil) == ""
      assert DecisionsExport.cell(42) == "42"
    end
  end

  describe "parse_range/2" do
    test "accepts a range and refuses bad ones" do
      assert DecisionsExport.parse_range("2026-11-01", "2026-11-30") == {:ok, ~D[2026-11-01], ~D[2026-11-30]}
      assert DecisionsExport.parse_range("2026-11-30", "2026-11-30") == {:ok, ~D[2026-11-30], ~D[2026-11-30]}
      assert {:error, "From must be a date."} = DecisionsExport.parse_range("", "2026-11-30")
      assert {:error, "To must be a date."} = DecisionsExport.parse_range("2026-11-01", "nope")
      assert {:error, "The From date is after the To date."} = DecisionsExport.parse_range("2026-12-01", "2026-11-01")
      assert {:error, "Choose at most 366 days."} = DecisionsExport.parse_range("2025-01-01", "2026-11-01")
    end
  end

  describe "csv/2" do
    test "one row per decision and sign-off, with the BA, outcome and findings", %{ba: ba, ba2: ba2} do
      file = claim()
      referral = decide(ba, file, "refer_for_investigation", "Matches earlier claims.")
      {:ok, sign_off} = Reviews.record_sign_off(ba2, file, %{"referral_id" => referral.id, "result" => "signed_off"})

      {_, 2} = result = DecisionsExport.csv(today(), today())
      [header, decision, signed] = parse(result)

      assert header == ~w(review_id recorded_at_utc app_claim_number claim_id batch kind outcome why_reviewed
                          ba_name ba_email rule_opinions note referral_review_id risk_when_decided
                          rules_triggered_when_decided)

      row = Enum.zip(header, decision) |> Map.new()
      assert row["review_id"] == to_string(referral.id)
      assert row["recorded_at_utc"] =~ ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/
      assert row["app_claim_number"] == to_string(file.id)
      assert row["claim_id"] == "EXP01"
      assert row["batch"] == "Export batch"
      assert row["kind"] == "Decision"
      assert row["outcome"] == "Refer for investigation"
      assert row["why_reviewed"] == "Flagged by the rules"
      assert row["ba_name"] == "Pat Analyst"
      assert row["ba_email"] == ba.email
      assert row["rule_opinions"] == "rule_a: agree; rule_b: disagree"
      assert row["note"] == "Matches earlier claims."
      assert row["referral_review_id"] == ""
      assert row["risk_when_decided"] == "HighRisk"
      assert row["rules_triggered_when_decided"] == "rule_a; rule_b"

      row = Enum.zip(header, signed) |> Map.new()
      assert row["review_id"] == to_string(sign_off.id)
      assert row["kind"] == "Sign-off"
      assert row["outcome"] == "Referral signed off"
      assert row["referral_review_id"] == to_string(referral.id)
      assert row["ba_email"] == ba2.email
    end

    test "a note that looks like a formula is neutralized", %{ba: ba} do
      decide(ba, claim(), "needs_more_info", "=HYPERLINK(\"http://evil\",\"x\")")
      [header, row] = parse(DecisionsExport.csv(today(), today()))
      assert Map.new(Enum.zip(header, row))["note"] == "'=HYPERLINK(\"http://evil\",\"x\")"
    end

    test "leaves out member details", %{ba: ba} do
      decide(ba, claim(), "legitimate", nil)
      {csv, 1} = DecisionsExport.csv(today(), today())
      refute IO.iodata_to_binary(csv) =~ "SECRETNAME"
    end

    test "takes whole days in Eastern time", %{ba: ba} do
      file = claim()
      # 23:30 Eastern on Nov 10 is 04:30 UTC on Nov 11.
      late = review_at(ba, file, ~U[2026-11-11 04:30:00.000000Z])
      # 00:10 Eastern on Nov 11.
      next = review_at(ba, file, ~U[2026-11-11 05:10:00.000000Z])

      ids = fn from, to ->
        [_header | rows] = parse(DecisionsExport.csv(from, to))
        Enum.map(rows, &hd/1)
      end

      assert ids.(~D[2026-11-10], ~D[2026-11-10]) == [to_string(late.id)]
      assert ids.(~D[2026-11-11], ~D[2026-11-11]) == [to_string(next.id)]
      assert ids.(~D[2026-11-10], ~D[2026-11-11]) == [to_string(late.id), to_string(next.id)]
      assert ids.(~D[2026-11-12], ~D[2026-11-12]) == []
    end

    test "an empty range gives just the header row" do
      {csv, 0} = DecisionsExport.csv(~D[2020-01-01], ~D[2020-01-02])
      assert [[_ | _]] = NimbleCSV.RFC4180.parse_string(IO.iodata_to_binary(csv), skip_headers: false)
      assert Repo.aggregate(from(r in Review), :count) == 0
    end
  end
end
