defmodule MedicaidClaimsChecker.Leie.NameMatchTest do
  use MedicaidClaimsChecker.DataCase, async: true

  alias MedicaidClaimsChecker.Claims
  alias MedicaidClaimsChecker.Claims.NppesProvider
  alias MedicaidClaimsChecker.Leie.{Exclusion, Importer}

  defp provider!(npi, name, state, entity_type \\ 1) do
    Repo.insert!(%NppesProvider{
      npi: npi,
      entity_type: entity_type,
      provider_name: name,
      state: state,
      enumeration_date: ~D[2010-01-01]
    })
  end

  defp exclusion!(attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.insert!(
      struct(
        %Exclusion{
          row_key: "key-#{System.unique_integer([:positive])}",
          last_name: "DOE",
          first_name: "JANE",
          state: "TX",
          dob: ~D[1975-04-02],
          address: "12 ELM ST",
          city: "AUSTIN",
          specialty: "NURSE/NURSES AIDE",
          exclusion_type: "1128b4",
          exclusion_date: ~D[2025-06-01],
          inserted_at: now,
          updated_at: now
        },
        attrs
      )
    )
  end

  defp matched(exclusion), do: Repo.reload!(exclusion).matched_npi

  describe "Importer.match_names/0" do
    test "matches the only NPPES individual with the same name and state, ignoring case" do
      provider!("1111111111", "Doe, Jane", "TX")
      e = exclusion!(%{})

      assert Importer.match_names() == 1
      assert matched(e) == "1111111111"
    end

    test "leaves an entry unmatched when several individuals share the name and state" do
      provider!("1111111111", "DOE, JANE", "TX")
      provider!("2222222222", "DOE, JANE", "TX")
      e = exclusion!(%{})

      assert Importer.match_names() == 0
      assert matched(e) == nil
    end

    test "needs the same state, and an individual rather than an organization" do
      provider!("1111111111", "DOE, JANE", "OK")
      provider!("2222222222", "DOE, JANE", "TX", 2)
      e = exclusion!(%{})

      Importer.match_names()
      assert matched(e) == nil
    end

    test "never matches an entry that has its own NPI, or one without a first name" do
      provider!("1111111111", "DOE, JANE", "TX")
      own = exclusion!(%{npi: "3333333333"})
      no_first = exclusion!(%{first_name: nil})

      Importer.match_names()
      assert matched(own) == nil
      assert matched(no_first) == nil
    end

    test "is worked out afresh: a match whose NPPES record gained a namesake is cleared" do
      provider!("1111111111", "DOE, JANE", "TX")
      e = exclusion!(%{})
      Importer.match_names()

      provider!("2222222222", "DOE, JANE", "TX")
      Importer.match_names()
      assert matched(e) == nil
    end
  end

  describe "Claims.check_possible_excluded_providers/1" do
    defp claim(npi, date),
      do: %{"provider" => %{"npi" => npi}, "service_lines" => [%{"date_of_service" => date}]}

    test "asks for review, naming the LEIE details to check" do
      exclusion!(%{matched_npi: "1111111111"})

      assert {:review, reason} =
               Claims.check_possible_excluded_providers(claim("1111111111", "2026-01-15"))

      assert reason =~ "Possible match, not confirmed: provider NPI 1111111111"
      assert reason =~ "named DOE, JANE in TX"
      assert reason =~ "excluded from 2025-06-01"
      assert reason =~ "born 1975-04-02; 12 ELM ST, AUSTIN, TX; NURSE/NURSES AIDE"
      assert reason =~ "may be someone else with the same name"
    end

    test "passes a service before the exclusion" do
      exclusion!(%{matched_npi: "1111111111"})
      assert Claims.check_possible_excluded_providers(claim("1111111111", "2025-01-15")) == :ok
    end

    test "leaves an NPI with a confirmed exclusion to ExcludedProvider" do
      exclusion!(%{matched_npi: "1111111111"})
      exclusion!(%{npi: "1111111111", last_name: "OTHER"})

      assert {:reject, _} = Claims.check_excluded_providers(claim("1111111111", "2026-01-15"))
      assert Claims.check_possible_excluded_providers(claim("1111111111", "2026-01-15")) == :ok
    end
  end
end
