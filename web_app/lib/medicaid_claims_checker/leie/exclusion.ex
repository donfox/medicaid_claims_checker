defmodule MedicaidClaimsChecker.Leie.Exclusion do
  @moduledoc """
  One row of the OIG List of Excluded Individuals/Entities (LEIE): a person
  or business barred from Medicaid and other federal healthcare programs.

  An exclusion does not deactivate the provider's NPI, so the NPPES checks
  cannot see it. Most rows have no NPI (OIG records it only for some), so a
  match may need the name and address.

  Rows are written only by `Leie.Importer`. A row OIG no longer lists keeps
  its data and gets `removed_on`: usually the provider was reinstated, and a
  late claim for a service during the exclusion must still be caught.
  """

  use Ecto.Schema

  schema "leie_exclusions" do
    field(:row_key, :string)
    field(:last_name, :string)
    field(:first_name, :string)
    field(:middle_name, :string)
    field(:business_name, :string)
    # OIG's broad category, e.g. "PHARMACY", "OTHER BUSINESS", "IND- LIC HC SERV PRO".
    field(:general, :string)
    field(:specialty, :string)
    field(:upin, :string)
    field(:npi, :string)
    field(:dob, :date)
    field(:address, :string)
    field(:city, :string)
    field(:state, :string)
    field(:zip, :string)
    # The Social Security Act section, e.g. "1128a1" (program-related conviction).
    field(:exclusion_type, :string)
    field(:exclusion_date, :date)
    field(:reinstatement_date, :date)
    field(:waiver_date, :date)
    field(:waiver_state, :string)
    # For a row with no NPI: the NPI of the only NPPES individual with the
    # same name and state (Importer.match_names/0). A possible match, never
    # confirmed: the PossibleExcludedProvider rule only flags it for review.
    field(:matched_npi, :string)
    # Date of the first import this row was missing from; nil while listed.
    field(:removed_on, :date)

    timestamps(type: :utc_datetime)
  end
end
