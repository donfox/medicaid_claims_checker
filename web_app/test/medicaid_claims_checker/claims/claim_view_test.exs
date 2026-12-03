defmodule MedicaidClaimsChecker.Claims.ClaimViewTest do
  use ExUnit.Case, async: true

  alias MedicaidClaimsChecker.Claims.ClaimView

  # The stored form of a translated 837P, as in edi_files.json_output.
  @claim %{
    "claim_id" => "VIEW01",
    "transaction_type" => "837P",
    "payer" => %{"name" => "STATE MEDICAID PROGRAM", "payer_id" => "STMED01"},
    "patient" => %{
      "name" => %{"first" => "ALEX", "middle" => nil, "last" => "TESTPATIENT"},
      "gender" => "F",
      "date_of_birth" => "19850315"
    },
    "subscriber" => %{
      "first_name" => "ALEX",
      "last_name" => "TESTPATIENT",
      "member_id" => "MCD000000001",
      "date_of_birth" => "19850315",
      "address" => %{"street" => "200 MEMBER ST", "city" => "CHICAGO", "state" => "IL", "zip" => "60602"},
      "group_number" => nil
    },
    "billing_provider" => %{
      "name" => "MIDWEST INTERNAL MEDICINE ASSOCIATES LLC",
      "npi" => "1003001538",
      "taxonomy" => "207R00000X",
      "address" => %{"street" => "1728 MARION WALDO RD", "city" => "MARION", "state" => "OH", "zip" => "433027457"}
    },
    "rendering_provider" => nil,
    "claim_totals" => %{"total_charges" => 150.0},
    "claim_details" => %{"place_of_service" => "11", "frequency_code" => "1"},
    "diagnosis_codes" => [%{"code" => "Z0000", "qualifier" => "ABK"}, %{"code" => "E119", "qualifier" => "ABF"}],
    "service_lines" => [
      %{
        "line_number" => 1,
        "date_of_service" => "20260901",
        "procedure_code" => "99213",
        "modifiers" => ["25"],
        "units" => "1",
        "unit_type" => "UN",
        "charge_amount" => "150.00",
        "place_of_service" => "11",
        "diagnosis_pointer" => "1"
      }
    ]
  }

  describe "summary/1" do
    test "shows the claim and provider, and the member only as sex and age" do
      s = ClaimView.summary(@claim)

      assert s.claim_id == "VIEW01"
      assert s.total_charges == "$150.00"
      assert s.billing_provider.npi == "1003001538"
      assert s.billing_provider.address == "1728 MARION WALDO RD MARION, OH 433027457"
      assert s.rendering_provider == nil
      assert s.member_sex == "F"
      # Born 1985-03-15, served 2026-09-01.
      assert s.member_age == "41"

      refute inspect(s) =~ "TESTPATIENT"
      refute inspect(s) =~ "MCD000000001"
      refute inspect(s) =~ "19850315"
      refute inspect(s) =~ "MEMBER ST"
    end

    test "survives a claim with missing and wrongly typed fields" do
      odd = %{"claim_id" => 7, "payer" => "not a map", "service_lines" => "x", "diagnosis_codes" => [1, nil]}

      s = ClaimView.summary(odd)
      assert s.claim_id == "7"
      assert s.payer == nil
      assert s.billing_provider == nil
      assert s.member_age == nil
      assert ClaimView.service_lines(odd) == []
      assert ClaimView.diagnosis_codes(odd) == []
      assert ClaimView.member(odd).patient_name == nil
      assert ClaimView.summary(%{}).total_charges == nil
    end
  end

  test "member/1 holds the identifying details" do
    m = ClaimView.member(@claim)

    assert m.patient_name == "ALEX TESTPATIENT"
    assert m.member_id == "MCD000000001"
    assert m.date_of_birth == "1985-03-15"
    assert m.address == "200 MEMBER ST CHICAGO, IL 60602"
    assert m.group_number == nil
  end

  test "diagnosis_codes/1 numbers the codes and adds the ICD-10 dot" do
    assert [
             %{pointer: 1, code: "Z00.00", kind: "Principal"},
             %{pointer: 2, code: "E11.9", kind: "Other"}
           ] = ClaimView.diagnosis_codes(@claim)
  end

  test "service_lines/1 formats dates and charges" do
    assert [%{date_from: "2026-09-01", charge: "$150.00", modifiers: ["25"], line_number: "1"}] =
             ClaimView.service_lines(@claim)
  end

  describe "age/2" do
    test "counts whole years, the day before a birthday included" do
      assert ClaimView.age("20000601", ~D[2026-05-31]) == "25"
      assert ClaimView.age("20000601", ~D[2026-06-01]) == "26"
    end

    test "reads CCYY-MM-DD birth dates too, as some JSON claims write them" do
      assert ClaimView.age("1952-09-30", ~D[2026-09-01]) == "73"
    end

    test "says 90+ above 89" do
      assert ClaimView.age("19360101", ~D[2026-01-01]) == "90+"
      assert ClaimView.age("19370102", ~D[2026-01-01]) == "88"
    end

    test "is nil for an unreadable or future birth date" do
      assert ClaimView.age("03/15/1985", ~D[2026-01-01]) == nil
      assert ClaimView.age("19851399", ~D[2026-01-01]) == nil
      assert ClaimView.age("20300101", ~D[2026-01-01]) == nil
      assert ClaimView.age(nil, ~D[2026-01-01]) == nil
    end
  end

  test "charges are shown with thousands separators" do
    charges = fn amount -> ClaimView.summary(%{"claim_totals" => %{"total_charges" => amount}}).total_charges end

    assert charges.(64_000.0) == "$64,000.00"
    assert charges.("1234567.5") == "$1,234,567.50"
    assert charges.(999) == "$999.00"
    assert charges.(0) == "$0.00"
    assert charges.(-12.5) == "-$12.50"
    assert charges.("not a number") == "not a number"
  end

  test "original/1 is the stored claim as JSON" do
    assert ClaimView.original(@claim) =~ ~s("member_id": "MCD000000001")
  end
end
