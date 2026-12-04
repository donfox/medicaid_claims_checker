defmodule MedicaidClaimsChecker.Claims.EvaluatorTest do
  use MedicaidClaimsChecker.DataCase

  alias MedicaidClaimsChecker.Claims
  alias MedicaidClaimsChecker.Claims.Evaluator
  alias MedicaidClaimsChecker.X12.SegmentMapper

  # Real X12Translator output fixtures — the claims that were previously mis-evaluated
  @lab_work Jason.decode!(
              MedicaidClaimsChecker.TestData.read!(
                "converter_output/valid_837p_lab_work.json"
              )
            )
  @preventive Jason.decode!(
                MedicaidClaimsChecker.TestData.read!(
                  "converter_output/valid_837p_preventive.json"
                )
              )

  setup do
    bypass = Bypass.open()

    Application.put_env(
      :medicaid_claims_checker,
      :rule_engine_url,
      "http://localhost:#{bypass.port}"
    )

    on_exit(fn ->
      Application.delete_env(:medicaid_claims_checker, :rule_engine_url)
    end)

    {:ok, bypass: bypass}
  end

  defp ingest_batch!(claims, batch_id \\ "eval-test-#{System.unique_integer([:positive])}") do
    params = %{
      "batch_id" => batch_id,
      "source" => "evaluator-test",
      "claims" => claims
    }

    {:ok, %{batch: batch}} = Claims.ingest_batch(params)
    batch
  end

  defp make_claim(filename, claim_amount) do
    %{
      "filename" => filename,
      "claim" => %{
        "claim_id" => "CLM-#{filename}",
        "provider" => %{"name" => "Test Clinic", "state" => "MO"},
        "service_lines" => [
          %{
            "procedure_code" => "99213",
            "line_amount" => claim_amount,
            "date_of_service" => "2026-01-15"
          }
        ],
        "claim_totals" => %{"total_submitted" => claim_amount},
        "2300" => %{"CLM" => %{"claim_amount" => claim_amount, "facility_type" => "Outpatient"}},
        "2400" => %{
          "SV1" => %{"place_of_service" => "11"},
          "DTP" => %{"service_day_of_week" => "TUE"}
        }
      }
    }
  end

  defp create_rule!(name, rule_text) do
    {:ok, rule} = Claims.create_business_rule(%{name: name, rule_text: rule_text, active: true})
    rule
  end

  defp insert_active_nppes_provider(npi) do
    Repo.insert!(%MedicaidClaimsChecker.Claims.NppesProvider{
      npi: npi,
      entity_type: 2,
      provider_name: "Active Provider #{npi}",
      state: "IL",
      enumeration_date: ~D[2010-01-01],
      deactivation_date: nil
    })
  end

  defp engine_response(results) do
    Jason.encode!(%{
      "totalClaims" => length(results),
      "batchResults" =>
        Enum.map(results, fn {risk, matched, rule_results} ->
          %{
            "report" => %{
              "overallRisk" => risk,
              "matchedRules" => matched,
              "totalRules" => 1,
              "results" => rule_results
            }
          }
        end)
    })
  end

  describe "evaluate_batch/1 with no active rules" do
    test "marks batch completed without calling engine" do
      batch = ingest_batch!([make_claim("clean.json", 150)])

      Evaluator.evaluate_batch(batch)

      updated = Claims.get_batch_by_batch_id(batch.batch_id)
      assert updated.status == "completed"
    end
  end

  describe "evaluate_batch/1 with empty translated files" do
    test "marks batch completed immediately" do
      batch = ingest_batch!([make_claim("clean.json", 150)])

      # Manually mark all files as already processed
      Claims.list_files_for_batch(batch.id)
      |> Enum.each(fn f -> Claims.update_edi_file_evaluation(f, %{status: "evaluated"}) end)

      {:ok, updated} = Evaluator.evaluate_batch(batch)
      assert updated.status == "completed"
    end
  end

  describe "evaluate_batch/1 with rules and engine" do
    test "evaluates claims via the rules engine and stores results", %{bypass: bypass} do
      create_rule!(
        "high_value_review",
        ~s|RULE high_value_review "Flag high-value claims" WHEN financial.claim_amount > 50000 THEN REQUIRE_REVIEW "High value";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        assert length(payload["claims"]) == 2

        resp =
          engine_response([
            {"LowRisk", 0, []},
            {"HighRisk", 1,
             [
               %{
                 "resultRuleName" => "high_value_review",
                 "resultMatched" => true,
                 "resultAction" => %{"tag" => "RequireReview'", "contents" => "High value"},
                 "resultDetails" => "Exceeds high-value threshold"
               }
             ]}
          ])

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, resp)
      end)

      batch =
        ingest_batch!([
          make_claim("clean.json", 150),
          make_claim("expensive.json", 75_000)
        ])

      Evaluator.evaluate_batch(batch)

      # Verify batch is completed
      updated_batch = Claims.get_batch_by_batch_id(batch.batch_id)
      assert updated_batch.status == "completed"
      assert updated_batch.completed_at != nil

      # Verify individual file results
      files = Claims.list_files_for_batch(batch.id)
      clean = Enum.find(files, &(&1.filename == "clean.json"))
      expensive = Enum.find(files, &(&1.filename == "expensive.json"))

      assert clean.status == "evaluated"
      assert clean.evaluation_report["overallRisk"] == "LowRisk"

      assert expensive.status == "evaluated"
      assert Claims.flagged_for_review?(expensive.evaluation_report)
      assert expensive.evaluation_report["overallRisk"] == "HighRisk"
      assert expensive.evaluation_report["matchedRules"] == 1

      # The translated claim is kept as evidence, not overwritten by the report
      assert expensive.json_output["claim_id"] == "CLM-expensive.json"
      refute Map.has_key?(expensive.json_output, "overallRisk")

      assert Claims.batch_summary(batch.id).flagged_for_review == 1
    end

    test "flags CriticalRisk claims for review without changing status", %{bypass: bypass} do
      create_rule!(
        "extreme_amount",
        ~s|RULE extreme_amount "Extreme billing" WHEN financial.claim_amount > 1000000 THEN FLAG_FRAUD "Extreme amount";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        resp =
          engine_response([
            {"CriticalRisk", 2,
             [
               %{
                 "resultRuleName" => "extreme_amount",
                 "resultMatched" => true,
                 "resultAction" => %{"tag" => "FlagFraud'", "contents" => "Extreme amount"},
                 "resultDetails" => "Extreme billing amount"
               }
             ]}
          ])

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, resp)
      end)

      batch = ingest_batch!([make_claim("extreme.json", 1_500_000)])
      Evaluator.evaluate_batch(batch)

      files = Claims.list_files_for_batch(batch.id)
      assert hd(files).status == "evaluated"
      assert Claims.flagged_for_review?(hd(files).evaluation_report)
      assert hd(files).evaluation_report["overallRisk"] == "CriticalRisk"
    end

    # No Bypass expectation is set: any request to the engine fails the test.
    test "refuses a batch over the claim limit without calling the engine" do
      create_rule!(
        "some_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      batch = ingest_batch!([make_claim("first.json", 100)])
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      1..Evaluator.max_batch_claims()
      |> Enum.map(fn i ->
        %{
          filename: "extra_#{i}.json",
          file_path: "extra_#{i}.json",
          json_output: %{"claim_id" => "CLM-#{i}"},
          status: "translated",
          batch_id: batch.id,
          inserted_at: now,
          updated_at: now
        }
      end)
      |> Enum.chunk_every(5_000)
      |> Enum.each(&Repo.insert_all(MedicaidClaimsChecker.Claims.EdiFile, &1))

      Phoenix.PubSub.subscribe(MedicaidClaimsChecker.PubSub, Evaluator.topic())
      Evaluator.evaluate_batch(batch)

      assert Claims.get_batch_by_batch_id(batch.batch_id).status == "failed"
      assert_receive {:batch_failed, %{reason: reason}}
      assert reason =~ "This batch has 15001 claims; the limit is 15000."
    end

    test "a rate-limited (429) chunk is sent again and the batch completes", %{bypass: bypass} do
      create_rule!(
        "some_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      calls = :counters.new(1, [])

      Bypass.expect(bypass, "POST", "/api/batch-evaluate", fn conn ->
        :counters.add(calls, 1, 1)

        if :counters.get(calls, 1) == 1 do
          conn
          |> Plug.Conn.put_resp_header("retry-after", "60")
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.resp(429, ~s|{"error": "Rate limit exceeded"}|)
        else
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.resp(200, engine_response([{"LowRisk", 0, []}]))
        end
      end)

      batch = ingest_batch!([make_claim("limited.json", 100)])

      log = ExUnit.CaptureLog.capture_log(fn -> Evaluator.evaluate_batch(batch) end)

      assert :counters.get(calls, 1) == 2
      assert log =~ "Rules engine rate limit reached; sending the chunk again"
      assert Claims.get_batch_by_batch_id(batch.batch_id).status == "completed"
      assert hd(Claims.list_files_for_batch(batch.id)).status == "evaluated"
    end

    test "a chunk still rate-limited after three retries fails the batch", %{bypass: bypass} do
      create_rule!(
        "some_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      calls = :counters.new(1, [])

      Bypass.expect(bypass, "POST", "/api/batch-evaluate", fn conn ->
        :counters.add(calls, 1, 1)

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(429, ~s|{"error": "Rate limit exceeded"}|)
      end)

      batch = ingest_batch!([make_claim("limited.json", 100)])
      ExUnit.CaptureLog.capture_log(fn -> Evaluator.evaluate_batch(batch) end)

      assert :counters.get(calls, 1) == 4
      assert Claims.get_batch_by_batch_id(batch.batch_id).status == "failed"
    end

    test "retry_after_ms reads whole seconds, at most 60, defaulting to 60" do
      assert Evaluator.retry_after_ms(["5"]) == 5_000
      assert Evaluator.retry_after_ms([" 0 "]) == 0
      assert Evaluator.retry_after_ms(["3600"]) == 60_000
      assert Evaluator.retry_after_ms([]) == 60_000
      assert Evaluator.retry_after_ms(["Wed, 21 Oct 2026 07:28:00 GMT"]) == 60_000
      assert Evaluator.retry_after_ms(["-1"]) == 60_000
    end

    test "marks batch failed when engine returns error", %{bypass: bypass} do
      create_rule!(
        "some_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(500, ~s|{"error": "internal engine error"}|)
      end)

      batch = ingest_batch!([make_claim("fail.json", 100)])
      Evaluator.evaluate_batch(batch)

      updated = Claims.get_batch_by_batch_id(batch.batch_id)
      assert updated.status == "failed"
    end
  end

  describe "evaluate_batch/1 with NPPES pre-validation" do
    test "rejects claims with deactivated provider NPI", %{bypass: bypass} do
      # Insert a deactivated provider
      Repo.insert!(%MedicaidClaimsChecker.Claims.NppesProvider{
        npi: "1234567890",
        entity_type: 1,
        provider_name: "Deactivated Doctor",
        state: "MO",
        enumeration_date: ~D[2010-01-01],
        deactivation_date: ~D[2025-01-01]
      })

      create_rule!(
        "test_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      # Engine is still called; NPPES finding is merged onto the engine report.
      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, engine_response([{"LowRisk", 0, []}]))
      end)

      claim_with_npi = %{
        "filename" => "deactivated_npi.json",
        "claim" => %{
          "claim_id" => "CLM-DEACT",
          "provider" => %{"name" => "Deactivated Doctor", "npi" => "1234567890", "state" => "MO"},
          "service_lines" => [
            %{
              "procedure_code" => "99213",
              "line_amount" => 150,
              "date_of_service" => "2026-01-15"
            }
          ],
          "2300" => %{"CLM" => %{"claim_amount" => 150}},
          "2400" => %{"SV1" => %{"place_of_service" => "11"}}
        }
      }

      batch = ingest_batch!([claim_with_npi])
      Evaluator.evaluate_batch(batch)

      updated_batch = Claims.get_batch_by_batch_id(batch.batch_id)
      assert updated_batch.status == "completed"

      files = Claims.list_files_for_batch(batch.id)
      file = hd(files)
      assert file.status == "evaluated"
      assert Claims.flagged_for_review?(file.evaluation_report)
      assert file.evaluation_report["overallRisk"] == "CriticalRisk"

      nppes_result =
        Enum.find(file.evaluation_report["results"], fn result ->
          result["resultRuleName"] == "NPPESProviderLookup"
        end)

      assert nppes_result
      assert nppes_result["resultDetails"] =~ "deactivated"

      # The summary counts the NPPES finding, like totalRules and matchedRules.
      assert file.evaluation_report["totalRules"] == 1
      assert file.evaluation_report["matchedRules"] == 1

      assert file.evaluation_report["summary"] ==
               "Evaluated 1 rules, 1 matched. Overall risk: CriticalRisk"
    end

    test "rejects claims with unknown NPI", %{bypass: bypass} do
      create_rule!(
        "test_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, engine_response([{"LowRisk", 0, []}]))
      end)

      claim_with_unknown_npi = %{
        "filename" => "unknown_npi.json",
        "claim" => %{
          "claim_id" => "CLM-UNKNOWN",
          "provider" => %{"name" => "Unknown Doc", "npi" => "9999999999", "state" => "MO"},
          "service_lines" => [
            %{
              "procedure_code" => "99213",
              "line_amount" => 150,
              "date_of_service" => "2026-01-15"
            }
          ],
          "2300" => %{"CLM" => %{"claim_amount" => 150}},
          "2400" => %{"SV1" => %{"place_of_service" => "11"}}
        }
      }

      batch = ingest_batch!([claim_with_unknown_npi])
      Evaluator.evaluate_batch(batch)

      files = Claims.list_files_for_batch(batch.id)
      file = hd(files)
      assert file.status == "evaluated"
      assert Claims.flagged_for_review?(file.evaluation_report)

      nppes_result =
        Enum.find(file.evaluation_report["results"], fn result ->
          result["resultRuleName"] == "NPPESProviderLookup"
        end)

      assert nppes_result
      assert nppes_result["resultDetails"] =~ "not found"
    end

    test "mixed batch: NPPES-rejected + engine-evaluated claims", %{bypass: bypass} do
      # Insert an unknown NPI scenario + a clean claim
      create_rule!(
        "value_rule",
        ~s|RULE value "Value check" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)
        assert length(payload["claims"]) == 2

        resp = engine_response([{"LowRisk", 0, []}, {"LowRisk", 0, []}])

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, resp)
      end)

      claims = [
        # This claim has unknown NPI — still engine-evaluated, but NPPES adds rejection finding
        %{
          "filename" => "bad_npi.json",
          "claim" => %{
            "claim_id" => "CLM-BAD",
            "provider" => %{"name" => "Unknown", "npi" => "0000000000", "state" => "MO"},
            "service_lines" => [
              %{
                "procedure_code" => "99213",
                "line_amount" => 100,
                "date_of_service" => "2026-01-15"
              }
            ],
            "2300" => %{"CLM" => %{"claim_amount" => 100}},
            "2400" => %{"SV1" => %{"place_of_service" => "11"}}
          }
        },
        # This claim has no NPI — passes NPPES and only has engine findings
        make_claim("clean.json", 200)
      ]

      batch = ingest_batch!(claims)
      Evaluator.evaluate_batch(batch)

      updated_batch = Claims.get_batch_by_batch_id(batch.batch_id)
      assert updated_batch.status == "completed"

      files = Claims.list_files_for_batch(batch.id)
      bad = Enum.find(files, &(&1.filename == "bad_npi.json"))
      clean = Enum.find(files, &(&1.filename == "clean.json"))

      assert bad.status == "evaluated"

      assert Claims.flagged_for_review?(bad.evaluation_report)
      assert clean.status == "evaluated"

      bad_nppes_result =
        Enum.find(bad.evaluation_report["results"], fn result ->
          result["resultRuleName"] == "NPPESProviderLookup"
        end)

      assert bad_nppes_result

      refute Enum.any?(clean.evaluation_report["results"] || [], fn result ->
               result["resultRuleName"] == "NPPESProviderLookup"
             end)
    end
  end

  # ---------------------------------------------------------------------------
  # Full pipeline tests using real X12 fixture claims
  #
  # These tests verify the complete ingest → normalize → evaluate → store path
  # for claims that previously failed due to schema mismatch.  Two things are
  # tested for each fixture:
  #   1. The payload sent to the rules engine is correctly normalized
  #      (i.e., the right fields are in the right places before evaluation).
  #   2. The end result is stored as "evaluated" / "LowRisk" (not flagged for review).
  # ---------------------------------------------------------------------------

  describe "evaluate_batch/1 with real X12 fixture claims" do
    test "lab_work 837P — normalizes correctly and evaluates as LowRisk", %{bypass: bypass} do
      insert_active_nppes_provider("1003001850")
      insert_active_nppes_provider("1003000423")

      create_rule!(
        "missing_required_fields",
        ~s|RULE missing_required_fields "Mandatory fields must be present" WHEN claim_id IS NULL OR provider.npi IS NULL OR patient.date_of_birth IS NULL OR financial.claim_amount IS NULL THEN REJECT "Missing required claim field";|
      )

      create_rule!(
        "missing_diagnosis_codes",
        ~s|RULE missing_diagnosis_codes "No diagnosis codes" WHEN COUNT(diagnosis_codes) = 0 THEN REJECT "No diagnosis codes present on claim";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        # Verify the normalized structure was sent — this is the core assertion:
        # the engine must receive business schema, not the raw X12 nested schema.
        assert length(payload["claims"]) == 1
        [claim] = payload["claims"]

        assert claim["claim_id"] == "CLM100002",
               "claim_id must be at top level, not nested under claim.claim_id"

        assert get_in(claim, ["provider", "npi"]) == "1003001850",
               "provider.npi must come from billing_provider.npi"

        assert get_in(claim, ["patient", "date_of_birth"]) == "19551108",
               "patient.date_of_birth must come from claim.subscriber.date_of_birth"

        assert get_in(claim, ["financial", "claim_amount"]) == 450.0,
               "financial.claim_amount must be a float parsed from total_charge_amount"

        assert length(claim["diagnosis_codes"]) == 2,
               "diagnosis_codes must be mapped from claim.diagnosis_codes"

        assert hd(claim["service_lines"])["date_of_service"] == "20260307",
               "service_line.date_of_service must be mapped from service_date"

        assert get_in(claim, ["billing_provider", "taxonomy"]) == "207R00000X",
               "billing_provider.taxonomy must be mapped from taxonomy_code key"

        resp = engine_response([{"LowRisk", 0, []}])

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, resp)
      end)

      normalized = SegmentMapper.normalize(@lab_work)
      batch = ingest_batch!([%{"filename" => "valid_837p_lab_work.json", "claim" => normalized}])

      Evaluator.evaluate_batch(batch)

      files = Claims.list_files_for_batch(batch.id)
      file = hd(files)

      assert file.status == "evaluated",
             "Lab work claim should be 'evaluated', not '#{file.status}' — MissingRequiredFields must not fire"

      assert file.evaluation_report["overallRisk"] == "LowRisk"
      assert file.evaluation_report["matchedRules"] == 0
    end

    test "preventive 837P — normalizes correctly and evaluates as LowRisk", %{bypass: bypass} do
      insert_active_nppes_provider("1003000118")
      insert_active_nppes_provider("1003000142")

      create_rule!(
        "missing_required_fields",
        ~s|RULE missing_required_fields "Mandatory fields must be present" WHEN claim_id IS NULL OR provider.npi IS NULL OR patient.date_of_birth IS NULL OR financial.claim_amount IS NULL THEN REJECT "Missing required claim field";|
      )

      create_rule!(
        "missing_diagnosis_codes",
        ~s|RULE missing_diagnosis_codes "No diagnosis codes" WHEN COUNT(diagnosis_codes) = 0 THEN REJECT "No diagnosis codes present on claim";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        assert length(payload["claims"]) == 1
        [claim] = payload["claims"]

        assert claim["claim_id"] == "CLM100004"
        assert get_in(claim, ["provider", "npi"]) == "1003000118"
        assert get_in(claim, ["patient", "date_of_birth"]) == "20180905"
        assert get_in(claim, ["financial", "claim_amount"]) == 275.0
        assert length(claim["diagnosis_codes"]) == 1
        assert hd(claim["diagnosis_codes"])["code"] == "Z0000"
        assert length(claim["service_lines"]) == 3
        assert hd(claim["service_lines"])["date_of_service"] == "20260312"

        resp = engine_response([{"LowRisk", 0, []}])

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, resp)
      end)

      normalized = SegmentMapper.normalize(@preventive)

      batch =
        ingest_batch!([%{"filename" => "valid_837p_preventive.json", "claim" => normalized}])

      Evaluator.evaluate_batch(batch)

      files = Claims.list_files_for_batch(batch.id)
      file = hd(files)

      assert file.status == "evaluated",
             "Preventive claim should be 'evaluated', not '#{file.status}' — MissingRequiredFields must not fire"

      assert file.evaluation_report["overallRisk"] == "LowRisk"
      assert file.evaluation_report["matchedRules"] == 0
    end

    test "both real X12 claims in one batch are each evaluated correctly", %{bypass: bypass} do
      insert_active_nppes_provider("1003001850")
      insert_active_nppes_provider("1003000118")
      insert_active_nppes_provider("1003000423")
      insert_active_nppes_provider("1003000142")

      create_rule!(
        "missing_required_fields",
        ~s|RULE missing_required_fields "Mandatory fields must be present" WHEN claim_id IS NULL OR provider.npi IS NULL OR patient.date_of_birth IS NULL OR financial.claim_amount IS NULL THEN REJECT "Missing required claim field";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        payload = Jason.decode!(body)

        assert length(payload["claims"]) == 2

        claim_ids = Enum.map(payload["claims"], & &1["claim_id"])
        assert "CLM100002" in claim_ids
        assert "CLM100004" in claim_ids

        # Both claims must have non-nil required fields
        Enum.each(payload["claims"], fn claim ->
          refute is_nil(claim["claim_id"])
          refute is_nil(get_in(claim, ["provider", "npi"]))
          refute is_nil(get_in(claim, ["patient", "date_of_birth"]))
          refute is_nil(get_in(claim, ["financial", "claim_amount"]))
        end)

        resp = engine_response([{"LowRisk", 0, []}, {"LowRisk", 0, []}])

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, resp)
      end)

      claims = [
        %{
          "filename" => "valid_837p_lab_work.json",
          "claim" => SegmentMapper.normalize(@lab_work)
        },
        %{
          "filename" => "valid_837p_preventive.json",
          "claim" => SegmentMapper.normalize(@preventive)
        }
      ]

      batch = ingest_batch!(claims)
      Evaluator.evaluate_batch(batch)

      files = Claims.list_files_for_batch(batch.id)
      assert length(files) == 2
      assert Enum.all?(files, &(&1.status == "evaluated"))
      assert Enum.all?(files, &(&1.evaluation_report["overallRisk"] == "LowRisk"))
    end
  end

  describe "evaluate_batch/1 when the engine could not check a claim" do
    @timeout_result %{
      "claimIndex" => 1,
      "error" => "evaluation timed out after 30 s",
      "reason" => "timeout"
    }

    defp respond_with(bypass, batch_results) do
      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        body =
          Jason.encode!(%{
            "totalClaims" => length(batch_results),
            "batchResults" => batch_results
          })

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, body)
      end)
    end

    defp low_risk_result(index) do
      %{
        "claimIndex" => index,
        "report" => %{
          "overallRisk" => "LowRisk",
          "matchedRules" => 0,
          "totalRules" => 1,
          "results" => []
        }
      }
    end

    test "a timed-out claim is not assessed, never clean; the rest of the batch is kept",
         %{bypass: bypass} do
      create_rule!(
        "test_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      respond_with(bypass, [low_risk_result(0), @timeout_result])
      Phoenix.PubSub.subscribe(MedicaidClaimsChecker.PubSub, Evaluator.topic())

      batch = ingest_batch!([make_claim("ok.json", 100), make_claim("slow.json", 100)])
      Evaluator.evaluate_batch(batch)

      assert Claims.get_batch_by_batch_id(batch.batch_id).status == "completed"

      [ok, slow] = Claims.list_files_for_batch(batch.id)
      assert ok.status == "evaluated"
      assert ok.evaluation_report["overallRisk"] == "LowRisk"

      assert slow.status == "not_assessed"
      assert slow.evaluation_report == nil
      assert slow.error_message == "evaluation timed out after 30 s"
      assert slow.error_details == %{"reason" => "timeout"}
      refute Claims.flagged_for_review?(slow.evaluation_report)

      summary = Claims.batch_summary(batch.id)
      assert summary.total == 2
      assert summary.evaluated == 1
      assert summary.not_assessed == 1
      assert summary.clean == 1
      assert summary.flagged_for_review == 0

      assert_receive {:batch_completed, %{summary: %{not_assessed: 1}, files: files}}
      slow_entry = Enum.find(files, &(&1.filename == "slow.json"))
      assert slow_entry.status == "not_assessed"
      assert slow_entry.risk == "Not assessed"
      assert slow_entry.error == "evaluation timed out after 30 s"
    end

    test "a provider (NPPES) rejection is kept on a claim that timed out", %{bypass: bypass} do
      create_rule!(
        "test_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      respond_with(bypass, [Map.put(@timeout_result, "claimIndex", 0)])

      claim =
        make_claim("unknown_npi.json", 150)
        |> put_in(["claim", "provider", "npi"], "1999999999")

      batch = ingest_batch!([claim])
      Evaluator.evaluate_batch(batch)

      [file] = Claims.list_files_for_batch(batch.id)
      assert file.status == "not_assessed"
      assert file.error_message == "evaluation timed out after 30 s"
      assert file.evaluation_report["overallRisk"] == "CriticalRisk"
      assert Claims.flagged_for_review?(file.evaluation_report)

      assert [%{"resultRuleName" => "NPPESProviderLookup"}] = file.evaluation_report["results"]

      assert file.evaluation_report["summary"] ==
               "Rules not checked: evaluation timed out after 30 s. Provider check failed."

      summary = Claims.batch_summary(batch.id)
      assert summary.not_assessed == 1
      assert summary.clean == 0
    end

    test "an error without a reason is still not assessed", %{bypass: bypass} do
      create_rule!(
        "test_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      respond_with(bypass, [%{"claimIndex" => 0, "error" => "something went wrong"}])

      batch = ingest_batch!([make_claim("odd.json", 100)])
      Evaluator.evaluate_batch(batch)

      [file] = Claims.list_files_for_batch(batch.id)
      assert file.status == "not_assessed"
      assert file.error_message == "something went wrong"
      assert file.error_details == %{"reason" => "error"}
    end
  end

  describe "PubSub broadcasts" do
    test "broadcasts :batch_completed on success", %{bypass: bypass} do
      create_rule!(
        "pub_rule",
        ~s|RULE pub "Pub" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        resp = engine_response([{"LowRisk", 0, []}])

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, resp)
      end)

      Phoenix.PubSub.subscribe(MedicaidClaimsChecker.PubSub, Evaluator.topic())

      batch = ingest_batch!([make_claim("pub.json", 100)])
      Evaluator.evaluate_batch(batch)

      assert_receive {:batch_completed, %{batch_id: batch_id}}
      assert batch_id == batch.batch_id
    end

    test "broadcasts :batch_failed on engine error", %{bypass: bypass} do
      create_rule!(
        "fail_rule",
        ~s|RULE fail "Fail" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(500, ~s|{"error": "boom"}|)
      end)

      Phoenix.PubSub.subscribe(MedicaidClaimsChecker.PubSub, Evaluator.topic())

      batch = ingest_batch!([make_claim("fail.json", 100)])
      Evaluator.evaluate_batch(batch)

      assert_receive {:batch_failed, %{batch_id: batch_id}}
      assert batch_id == batch.batch_id
    end
  end

  describe "evaluate_batch/1 with the ExcludedProvider rule" do
    setup do
      insert_active_nppes_provider("1234567893")
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.insert!(%MedicaidClaimsChecker.Leie.Exclusion{
        row_key: "excluded-test",
        npi: "1234567893",
        exclusion_type: "1128a1",
        exclusion_date: ~D[2025-06-01],
        inserted_at: now,
        updated_at: now
      })

      create_rule!(
        "test_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      :ok
    end

    defp set_excluded_provider_status(status) do
      Repo.insert!(%MedicaidClaimsChecker.Claims.RuleCatalogue{
        name: "ExcludedProvider",
        entry_type: "Default Rule",
        status: status
      })
    end

    defp evaluate_excluded_claim(bypass) do
      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, engine_response([{"LowRisk", 0, []}]))
      end)

      claim =
        make_claim("excluded.json", 150)
        |> put_in(["claim", "provider", "npi"], "1234567893")

      batch = ingest_batch!([claim])
      Evaluator.evaluate_batch(batch)
      hd(Claims.list_files_for_batch(batch.id))
    end

    test "while Active, an excluded provider's claim gets a rejection and Critical risk",
         %{bypass: bypass} do
      set_excluded_provider_status("Active")
      file = evaluate_excluded_claim(bypass)

      assert file.status == "evaluated"
      assert file.evaluation_report["overallRisk"] == "CriticalRisk"
      assert Claims.flagged_for_review?(file.evaluation_report)

      finding =
        Enum.find(file.evaluation_report["results"], &(&1["resultRuleName"] == "ExcludedProvider"))

      assert finding["resultMatched"]
      assert finding["resultAction"]["tag"] == "RejectClaim'"
      assert finding["resultDetails"] =~ "on the OIG exclusion list (LEIE) from 2025-06-01"
      refute Enum.any?(file.evaluation_report["results"], &(&1["resultRuleName"] == "NPPESProviderLookup"))
    end

    test "while Inactive, the exclusion list is not checked", %{bypass: bypass} do
      set_excluded_provider_status("Inactive")
      file = evaluate_excluded_claim(bypass)

      assert file.evaluation_report["overallRisk"] == "LowRisk"
      refute Enum.any?(file.evaluation_report["results"], &(&1["resultRuleName"] == "ExcludedProvider"))
    end
  end

  describe "evaluate_batch/1 with NPPESProviderLookup switched on or off" do
    setup %{bypass: bypass} do
      Repo.insert!(%MedicaidClaimsChecker.Claims.NppesProvider{
        npi: "1234567890",
        entity_type: 1,
        provider_name: "Deactivated Doctor",
        enumeration_date: ~D[2010-01-01],
        deactivation_date: ~D[2025-01-01]
      })

      create_rule!(
        "test_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, engine_response([{"LowRisk", 0, []}]))
      end)

      :ok
    end

    defp evaluate_deactivated_claim do
      claim = make_claim("deactivated.json", 150) |> put_in(["claim", "provider", "npi"], "1234567890")
      batch = ingest_batch!([claim])
      Evaluator.evaluate_batch(batch)
      file = hd(Claims.list_files_for_batch(batch.id))
      {file, Enum.any?(file.evaluation_report["results"], &(&1["resultRuleName"] == "NPPESProviderLookup"))}
    end

    defp set_nppes_status(status) do
      Repo.insert!(%MedicaidClaimsChecker.Claims.RuleCatalogue{
        name: "NPPESProviderLookup",
        entry_type: "Default Rule",
        status: status
      })
    end

    test "while Active, a deactivated NPI is rejected" do
      set_nppes_status("Active")
      assert {%{evaluation_report: %{"overallRisk" => "CriticalRisk"}}, true} = evaluate_deactivated_claim()
    end

    test "while Inactive, NPIs are not checked against NPPES" do
      set_nppes_status("Inactive")
      assert {%{evaluation_report: %{"overallRisk" => "LowRisk"}}, false} = evaluate_deactivated_claim()
    end

    test "with no catalogue entry (seeds not run), the check still runs" do
      assert {_file, true} = evaluate_deactivated_claim()
    end
  end

  describe "evaluate_batch/1 with the PossibleExcludedProvider rule" do
    setup %{bypass: bypass} do
      insert_active_nppes_provider("1234567893")
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      Repo.insert!(%MedicaidClaimsChecker.Leie.Exclusion{
        row_key: "name-match-test",
        last_name: "DOE",
        first_name: "JANE",
        state: "IL",
        matched_npi: "1234567893",
        exclusion_type: "1128b4",
        exclusion_date: ~D[2025-06-01],
        inserted_at: now,
        updated_at: now
      })

      create_rule!(
        "test_rule",
        ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|
      )

      %{bypass: bypass}
    end

    defp evaluate_possible_match(bypass, engine_risk) do
      Bypass.expect_once(bypass, "POST", "/api/batch-evaluate", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(200, engine_response([{engine_risk, 0, []}]))
      end)

      claim = make_claim("possible.json", 150) |> put_in(["claim", "provider", "npi"], "1234567893")
      batch = ingest_batch!([claim])
      Evaluator.evaluate_batch(batch)
      file = hd(Claims.list_files_for_batch(batch.id))
      finding = Enum.find(file.evaluation_report["results"], &(&1["resultRuleName"] == "PossibleExcludedProvider"))
      {file, finding}
    end

    test "asks for review: High risk, flagged, not rejected", %{bypass: bypass} do
      {file, finding} = evaluate_possible_match(bypass, "LowRisk")

      assert finding["resultAction"]["tag"] == "RequireReview'"
      assert finding["resultDetails"] =~ "Possible match, not confirmed"
      assert file.evaluation_report["overallRisk"] == "HighRisk"
      assert Claims.flagged_for_review?(file.evaluation_report)
      assert file.evaluation_report["summary"] =~ "Overall risk: HighRisk"
    end

    test "never lowers a claim the engine rated Critical", %{bypass: bypass} do
      {file, finding} = evaluate_possible_match(bypass, "CriticalRisk")
      assert finding
      assert file.evaluation_report["overallRisk"] == "CriticalRisk"
    end

    test "switched off, no possible match is reported", %{bypass: bypass} do
      Repo.insert!(%MedicaidClaimsChecker.Claims.RuleCatalogue{
        name: "PossibleExcludedProvider",
        entry_type: "Default Rule",
        status: "Inactive"
      })

      {file, finding} = evaluate_possible_match(bypass, "LowRisk")
      assert finding == nil
      assert file.evaluation_report["overallRisk"] == "LowRisk"
    end
  end

  describe "evaluate_batch/1 and the random audit sample" do
    defp flagged_result(index) do
      %{
        "claimIndex" => index,
        "report" => %{
          "overallRisk" => "HighRisk",
          "matchedRules" => 1,
          "totalRules" => 1,
          "results" => [
            %{"resultRuleName" => "test", "resultMatched" => true, "resultAction" => %{"tag" => "RequireReview'"}}
          ]
        }
      }
    end

    setup do
      create_rule!("test_rule", ~s|RULE test "Test" WHEN financial.claim_amount > 0 THEN REQUIRE_REVIEW "Review";|)
      :ok
    end

    test "at 100% every clean claim is picked, never a flagged or not-assessed one", %{bypass: bypass} do
      {:ok, _} = MedicaidClaimsChecker.Reviews.set_audit_sample_percent("100")
      respond_with(bypass, [low_risk_result(0), flagged_result(1), @timeout_result |> Map.put("claimIndex", 2)])

      batch = ingest_batch!([make_claim("clean.json", 100), make_claim("flagged.json", 100), make_claim("slow.json", 100)])
      Evaluator.evaluate_batch(batch)

      [clean, flagged, slow] = Claims.list_files_for_batch(batch.id)
      assert %DateTime{} = clean.audit_sampled_at
      assert flagged.audit_sampled_at == nil
      assert slow.status == "not_assessed"
      assert slow.audit_sampled_at == nil
    end

    test "at 0% no claim is picked", %{bypass: bypass} do
      {:ok, _} = MedicaidClaimsChecker.Reviews.set_audit_sample_percent("0")
      respond_with(bypass, [low_risk_result(0), low_risk_result(1)])

      batch = ingest_batch!([make_claim("a.json", 100), make_claim("b.json", 100)])
      Evaluator.evaluate_batch(batch)

      assert Enum.all?(Claims.list_files_for_batch(batch.id), &(&1.audit_sampled_at == nil))
    end
  end
end
