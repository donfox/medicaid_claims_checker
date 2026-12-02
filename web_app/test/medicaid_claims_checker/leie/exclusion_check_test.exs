defmodule MedicaidClaimsChecker.Leie.ExclusionCheckTest do
  use MedicaidClaimsChecker.DataCase, async: true

  alias MedicaidClaimsChecker.{Claims, Leie}
  alias MedicaidClaimsChecker.Leie.Exclusion

  @npi "1234567893"

  defp exclusion!(attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.insert!(
      struct(
        %Exclusion{
          row_key: "key-#{System.unique_integer([:positive])}",
          npi: @npi,
          exclusion_type: "1128b4",
          exclusion_date: ~D[2025-06-01],
          inserted_at: now,
          updated_at: now
        },
        attrs
      )
    )
  end

  defp claim(npi_paths, dates) do
    lines = Enum.map(dates, &%{"procedure_code" => "99213", "date_of_service" => &1})

    Enum.reduce(npi_paths, %{"service_lines" => lines}, fn path, acc ->
      put_in(acc, Enum.map(path, &Access.key(&1, %{})), @npi)
    end)
  end

  describe "Leie.check_npi/2" do
    test "an NPI not on the list passes" do
      assert Leie.check_npi(@npi, [~D[2026-01-15]]) == :ok
    end

    test "excluded from the exclusion date on, not before" do
      exclusion!(%{})

      assert Leie.check_npi(@npi, [~D[2025-05-31]]) == :ok
      assert {:excluded, %Exclusion{}, ~D[2025-06-01]} = Leie.check_npi(@npi, [~D[2025-06-01]])
    end

    test "not excluded on or after a reinstatement date" do
      exclusion!(%{reinstatement_date: ~D[2026-01-01]})

      assert {:excluded, _, _} = Leie.check_npi(@npi, ~D[2025-12-31])
      assert Leie.check_npi(@npi, ~D[2026-01-01]) == :ok
    end

    test "an exclusion OIG stopped listing still covers services before that" do
      exclusion!(%{removed_on: ~D[2026-03-01]})

      assert {:excluded, _, _} = Leie.check_npi(@npi, ~D[2026-02-15])
      assert Leie.check_npi(@npi, ~D[2026-03-01]) == :ok
    end

    test "reports the earliest excluded service date" do
      exclusion!(%{})

      assert {:excluded, _, ~D[2025-07-01]} =
               Leie.check_npi(@npi, [~D[2025-09-01], ~D[2025-05-01], ~D[2025-07-01]])
    end
  end

  describe "Claims.check_excluded_providers/1" do
    test "rejects a claim whose billing provider was excluded on the service date" do
      exclusion!(%{})

      assert {:reject, reason} =
               Claims.check_excluded_providers(
                 claim([["billing_provider", "npi"]], ["2026-01-15"])
               )

      assert reason ==
               "Provider NPI #{@npi} is on the OIG exclusion list (LEIE) from 2025-06-01 " <>
                 "(exclusion type 1128b4), service rendered on 2026-01-15"
    end

    test "checks the rendering provider in the X12 layout too" do
      exclusion!(%{})
      claim = claim([["claim", "rendering_provider", "npi"]], ["20260115"])
      assert {:reject, _} = Claims.check_excluded_providers(claim)
    end

    test "says when OIG has since stopped listing the exclusion" do
      exclusion!(%{removed_on: ~D[2026-03-01]})

      assert {:reject, reason} =
               Claims.check_excluded_providers(claim([["provider", "npi"]], ["2026-01-15"]))

      assert reason =~ "OIG stopped listing it on 2026-03-01, so it may have been reinstated"
    end

    test "passes a claim for a service before the exclusion" do
      exclusion!(%{})
      assert Claims.check_excluded_providers(claim([["provider", "npi"]], ["2025-01-15"])) == :ok
    end

    test "passes a claim with no NPI or no service date" do
      exclusion!(%{})
      assert Claims.check_excluded_providers(claim([], ["2026-01-15"])) == :ok
      assert Claims.check_excluded_providers(claim([["provider", "npi"]], [])) == :ok
    end
  end
end
