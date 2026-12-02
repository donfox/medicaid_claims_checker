defmodule MedicaidClaimsCheckerWeb.UseCases.NNppesProviderChecksTest do
  @moduledoc """
  N1–N12: the provider checks done before the engine. N1–N11 are the NPPES
  check, against the registry rows in test_data/nppes_extract.json; N12 is
  the ExcludedProvider check, against the exclusion-list rows in
  test_data/leie_extract.json.
  """
  use MedicaidClaimsCheckerWeb.UseCaseCase

  manifest_tests(~w(N2 N3 N4 N5 N6 N7 N8 N9 N10 N11 N12))

  # N1: an active provider passes. Every clean claim has one.
  manifest_tests_as("N1", [
    "claim_rule_checks/clean_claim/office_visit.json",
    "x12_files/837p_professional/clean_office_visit.x12"
  ])
end
