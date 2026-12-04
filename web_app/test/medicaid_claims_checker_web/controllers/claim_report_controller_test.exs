defmodule MedicaidClaimsCheckerWeb.ClaimReportControllerTest do
  @moduledoc "The printable claim report, /claims/:id/report."
  use MedicaidClaimsCheckerWeb.ConnCase, async: true

  import Ecto.Query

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
        "resultDetails" => "Charge is unusually low",
        "resultAction" => %{"tag" => "RequireReview'"}
      }
    ]
  }

  @claim %{
    "claim_id" => "RPT01",
    "transaction_type" => "837P",
    "claim_totals" => %{"total_charges" => 1234.5},
    "patient" => %{
      "name" => %{"first" => "JANE", "last" => "SECRETNAME"},
      "date_of_birth" => "1980-02-03",
      "gender" => "F"
    },
    "subscriber" => %{
      "first_name" => "JANE",
      "last_name" => "SECRETNAME",
      "member_id" => "MEMBERID999",
      "address" => %{"street" => "1 HIDDEN ST", "city" => "NOWHERE", "state" => "GA"}
    },
    "diagnosis_codes" => [%{"code" => "E119", "qualifier" => "ABK"}],
    "service_lines" => [%{"line_number" => 1, "procedure_code" => "99213", "charge_amount" => 1234.5, "units" => 1}]
  }

  defp claim(attrs \\ %{}) do
    batch =
      Repo.insert!(%Batch{
        batch_id: Ecto.UUID.generate(),
        batch_name: "Report test batch",
        source: "manual_upload",
        file_count: 1,
        status: "completed"
      })

    Repo.insert!(
      struct(
        %EdiFile{
          batch_id: batch.id,
          filename: "rpt.json",
          file_path: "ingest://x/rpt.json",
          status: "evaluated",
          json_output: @claim,
          evaluation_report: @report
        },
        attrs
      )
    )
  end

  setup do
    %{ba: AccountsFixtures.user_fixture(), ba2: AccountsFixtures.user_fixture()}
  end

  test "needs a login" do
    file = claim()
    conn = get(build_conn(), ~p"/claims/#{file.id}/report")
    assert redirected_to(conn) == ~p"/users/log-in"
  end

  test "shows the claim, findings and details, and the browser keeps no copy", %{ba: ba} do
    file = claim()
    conn = get(log_in_user(build_conn(), ba), ~p"/claims/#{file.id}/report")
    html = html_response(conn, 200)

    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert html =~ "Claim RPT01"
    assert html =~ "Report test batch"
    assert html =~ "suspicious_low_charge"
    assert html =~ "Charge is unusually low"
    assert html =~ "E11"
    assert html =~ "99213"
    assert html =~ "No decision yet."
    assert html =~ "Print or save as PDF"
    assert html =~ ba.email
  end

  test "leaves out member names, ID, date of birth and address", %{ba: ba} do
    file = claim()
    html = ba |> then(&log_in_user(build_conn(), &1)) |> get(~p"/claims/#{file.id}/report") |> html_response(200)

    for secret <- ["SECRETNAME", "JANE", "MEMBERID999", "1980-02-03", "HIDDEN ST", "NOWHERE"] do
      refute html =~ secret, "the report shows #{secret}"
    end

    assert html =~ "Sex F"
  end

  test "includes the review history with notes and rule opinions", %{ba: ba, ba2: ba2} do
    file = claim()

    {:ok, referral} =
      Reviews.record_decision(ba, file, %{
        "outcome" => "refer_for_investigation",
        "rule_opinions" => %{"suspicious_low_charge" => "agree"},
        "note" => "Pattern matches three earlier claims.",
        "based_on" => ""
      })

    {:ok, _} = Reviews.record_sign_off(ba2, file, %{"referral_id" => referral.id, "result" => "signed_off"})

    html = ba |> then(&log_in_user(build_conn(), &1)) |> get(~p"/claims/#{file.id}/report") |> html_response(200)

    assert html =~ "Final: referred for investigation"
    assert html =~ "Referral signed off"
    assert html =~ "Refer for investigation"
    assert html =~ "Pattern matches three earlier claims."
    assert html =~ "suspicious_low_charge: agree"
  end

  test "each report opened is written to the audit log", %{ba: ba} do
    file = claim()
    ba |> then(&log_in_user(build_conn(), &1)) |> get(~p"/claims/#{file.id}/report") |> html_response(200)

    assert [{"claim.report_viewed", user_id}] =
             Repo.all(
               from(e in Event,
                 where: e.target_type == "claim" and e.target_id == ^to_string(file.id),
                 select: {e.action, e.user_id}
               )
             )

    assert user_id == ba.id
  end

  test "a claim that was not kept shows only its findings", %{ba: ba} do
    file = claim(%{json_output: nil})
    html = ba |> then(&log_in_user(build_conn(), &1)) |> get(~p"/claims/#{file.id}/report") |> html_response(200)

    assert html =~ "The claim itself was not kept"
    assert html =~ "suspicious_low_charge"
  end

  test "an unknown claim is a 404 and writes nothing to the audit log", %{ba: ba} do
    for id <- ["999999999", "abc"] do
      html = ba |> then(&log_in_user(build_conn(), &1)) |> get("/claims/#{id}/report") |> html_response(404)
      assert html =~ "Claim not found"
    end

    assert Repo.aggregate(from(e in Event, where: e.action == "claim.report_viewed"), :count) == 0
  end

  test "says when a claim was picked for the random audit sample", %{ba: ba} do
    file =
      claim(%{
        evaluation_report: %{"overallRisk" => "LowRisk", "matchedRules" => 0, "results" => []},
        audit_sampled_at: ~U[2026-12-04 15:00:00Z]
      })

    html = html_response(get(log_in_user(build_conn(), ba), ~p"/claims/#{file.id}/report"), 200)
    assert html =~ ~s(id="report-random-audit")
    assert html =~ "No decision yet."
    refute html =~ "No review needed"
  end
end
