defmodule MedicaidClaimsChecker.Repo.Migrations.CreateLeieExclusions do
  use Ecto.Migration

  # The OIG List of Excluded Individuals/Entities (LEIE) and its refresh
  # settings, loaded the way nppes_providers is. See Leie.Importer.
  def change do
    create table(:leie_exclusions) do
      # A hash of every field in the OIG row: the file has no ID of its own,
      # and one business can be listed once per address.
      add(:row_key, :string, null: false)
      add(:last_name, :string)
      add(:first_name, :string)
      add(:middle_name, :string)
      add(:business_name, :string)
      add(:general, :string)
      add(:specialty, :string)
      add(:upin, :string)
      add(:npi, :string)
      add(:dob, :date)
      add(:address, :string)
      add(:city, :string)
      add(:state, :string)
      add(:zip, :string)
      add(:exclusion_type, :string, null: false)
      add(:exclusion_date, :date, null: false)
      add(:reinstatement_date, :date)
      add(:waiver_date, :date)
      add(:waiver_state, :string)
      add(:removed_on, :date)

      timestamps(type: :utc_datetime)
    end

    create(unique_index(:leie_exclusions, [:row_key]))
    create(index(:leie_exclusions, [:npi]))

    create table(:leie_refresh_config) do
      add(:auto_refresh, :boolean, default: true, null: false)
      add(:interval_seconds, :integer, default: 2_592_000, null: false)

      add(:download_url, :string,
        null: false,
        default: "https://oig.hhs.gov/exclusions/downloadables/UPDATED.csv"
      )

      add(:last_refresh_at, :utc_datetime)
      add(:last_row_count, :integer, default: 0, null: false)
      add(:last_status, :string, default: "never", null: false)
      add(:last_error, :text)

      timestamps(type: :utc_datetime)
    end
  end
end
