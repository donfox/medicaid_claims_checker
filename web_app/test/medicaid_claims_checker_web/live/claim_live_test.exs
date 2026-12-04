defmodule MedicaidClaimsCheckerWeb.ClaimLiveTest do
  use MedicaidClaimsCheckerWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias MedicaidClaimsChecker.Audit.Event
  alias MedicaidClaimsChecker.Claims.{Batch, EdiFile}
  alias MedicaidClaimsChecker.Repo

  @claim %{
    "claim_id" => "PAGE01",
    "transaction_type" => "837P",
    "patient" => %{"name" => %{"first" => "ALEX", "last" => "TESTPATIENT"}, "gender" => "F", "date_of_birth" => "19850315"},
    "subscriber" => %{"first_name" => "ALEX", "last_name" => "TESTPATIENT", "member_id" => "MCD000000001", "date_of_birth" => "19850315"},
    "billing_provider" => %{"name" => "MIDWEST INTERNAL MEDICINE ASSOCIATES LLC", "npi" => "1003001538"},
    "claim_totals" => %{"total_charges" => 150.0},
    "diagnosis_codes" => [],
    "service_lines" => [
      %{"line_number" => 1, "date_of_service" => "20260901", "procedure_code" => "99213", "charge_amount" => "150.00"}
    ]
  }

  @report %{
    "overallRisk" => "CriticalRisk",
    "matchedRules" => 1,
    "weightedScore" => 5,
    "results" => [
      %{
        "resultRuleName" => "missing_diagnosis_codes",
        "resultMatched" => true,
        "resultUndecided" => false,
        "resultDetails" => "Rule matched: Rejects claims that contain no diagnosis codes",
        "resultAction" => %{"tag" => "RejectClaim'", "contents" => "No diagnosis codes present on claim"}
      }
    ]
  }

  defp insert_claim(attrs \\ %{}) do
    batch =
      Repo.insert!(%Batch{
        batch_id: Ecto.UUID.generate(),
        batch_name: "Claim page test",
        source: "manual_upload",
        file_count: 1,
        status: "completed"
      })

    Repo.insert!(
      struct(
        %EdiFile{
          batch_id: batch.id,
          filename: "page01.json",
          file_path: "ingest://x/page01.json",
          status: "evaluated",
          json_output: @claim,
          evaluation_report: @report
        },
        attrs
      )
    )
  end

  defp events(action), do: Repo.all(from(e in Event, where: e.action == ^action))

  test "requires a logged-in user", %{conn: conn} do
    file = insert_claim()
    assert {:error, {:redirect, %{to: "/users/log-in"}}} = live(conn, ~p"/claims/#{file.id}")
  end

  describe "logged in" do
    setup :register_and_log_in_user

    test "the first, plain HTML response holds no claim contents and records nothing", %{conn: conn} do
      file = insert_claim()
      html = conn |> get(~p"/claims/#{file.id}") |> html_response(200)

      assert html =~ "Loading claim"
      refute html =~ "PAGE01"
      refute html =~ "MIDWEST"
      assert events("claim.viewed") == []
    end

    test "shows the claim and findings, hides member details, and records one view", %{conn: conn, user: user} do
      file = insert_claim()
      {:ok, view, html} = live(conn, ~p"/claims/#{file.id}")

      assert html =~ "Claim PAGE01"
      assert html =~ "CriticalRisk"
      assert html =~ "missing_diagnosis_codes"
      assert html =~ "MIDWEST INTERNAL MEDICINE ASSOCIATES LLC"
      assert html =~ "99213"
      assert html =~ "$150.00"
      assert html =~ "None on the claim."
      assert has_element?(view, "#reveal-member")

      refute html =~ "TESTPATIENT"
      refute html =~ "MCD000000001"
      refute html =~ "1985-03-15"

      assert [event] = events("claim.viewed")
      assert event.user_id == user.id
      assert {event.target_type, event.target_id} == {"claim", to_string(file.id)}
      assert event.details == %{"batch_id" => file.batch_id}
      refute inspect(event) =~ "page01"
    end

    test "revealing member details shows them and records it", %{conn: conn, user: user} do
      file = insert_claim()
      {:ok, view, _html} = live(conn, ~p"/claims/#{file.id}")

      html = view |> element("#reveal-member") |> render_click()
      assert html =~ "ALEX TESTPATIENT"
      assert html =~ "MCD000000001"
      assert html =~ "1985-03-15"

      assert [event] = events("claim.member_revealed")
      assert event.user_id == user.id
      assert event.target_id == to_string(file.id)

      refute view |> element("#hide-member") |> render_click() =~ "MCD000000001"
    end

    test "showing the original shows the stored claim and records it", %{conn: conn} do
      file = insert_claim()
      {:ok, view, _html} = live(conn, ~p"/claims/#{file.id}")

      html = view |> element("#show-original") |> render_click()
      assert html =~ "MCD000000001"
      assert [_] = events("claim.original_shown")
      assert events("claim.member_revealed") == []
    end

    test "a claim the engine could not check says so", %{conn: conn} do
      file = insert_claim(%{status: "not_assessed", evaluation_report: nil, error_message: "engine timed out"})
      {:ok, _view, html} = live(conn, ~p"/claims/#{file.id}")

      assert html =~ "Not assessed"
      assert html =~ "engine timed out"
    end

    test "a claim whose contents were not kept shows its findings and says so", %{conn: conn} do
      file = insert_claim(%{json_output: nil})
      {:ok, view, html} = live(conn, ~p"/claims/#{file.id}")

      assert html =~ "missing_diagnosis_codes"
      assert html =~ "The claim itself was not kept"
      refute has_element?(view, "#reveal-member")
      refute has_element?(view, "#show-original")

      render_click(view, "reveal_member", %{})
      assert events("claim.member_revealed") == []
    end

    test "an unknown or malformed claim number shows not found and records nothing", %{conn: conn} do
      for id <- ["999999999", "abc", "99999999999999999999999"] do
        {:ok, _view, html} = live(conn, "/claims/#{id}")
        assert html =~ "Claim not found"
      end

      assert events("claim.viewed") == []
    end

    test "Jobs History links an expanded claim to its claim page", %{conn: conn} do
      file = insert_claim()
      {:ok, view, _html} = live(conn, ~p"/")

      view |> element("button[aria-controls=batch-history-panel]") |> render_click()
      render_click(view, "toggle_batch_detail", %{"id" => "#{file.batch_id}"})
      render_click(view, "toggle_batch_file_detail", %{"id" => "#{file.id}"})

      assert view |> element("#open-claim-#{file.id}") |> render() =~ ~s(href="/claims/#{file.id}")
    end

    test "Jobs History links each claim's name to its claim page, without expanding it", %{conn: conn} do
      file = insert_claim()
      {:ok, view, _html} = live(conn, ~p"/")

      view |> element("button[aria-controls=batch-history-panel]") |> render_click()
      render_click(view, "toggle_batch_detail", %{"id" => "#{file.batch_id}"})

      assert has_element?(view, ~s(#claim-link-#{file.id}[href="/claims/#{file.id}"]), file.filename)
      refute has_element?(view, "#open-claim-#{file.id}")
    end
  end
end
