defmodule MedicaidClaimsChecker.Repo.Migrations.AddLeieNameMatching do
  use Ecto.Migration

  # Name matching for LEIE entries without an NPI (Leie.Importer.match_names/0)
  # and the PossibleExcludedProvider Default Rule that uses it.
  @description "Flags for review claims whose provider NPI is the only NPPES individual with the name and state of an LEIE entry that has no NPI; a possible match, not confirmed"

  def up do
    # The NPI of the one NPPES individual with the entry's name and state;
    # nil when there is none, several, or the entry has its own NPI.
    alter table(:leie_exclusions) do
      add(:matched_npi, :string)
    end

    create(index(:leie_exclusions, [:matched_npi]))

    # Looks up individuals by state and name (about 8 million rows to index).
    execute("""
    CREATE INDEX nppes_providers_individual_state_name_index
    ON nppes_providers (state, upper(provider_name)) WHERE entity_type = 1
    """)

    # Only in a database already seeded with the Default Rules; the seeds add
    # it to new ones.
    execute("""
    INSERT INTO rule_catalogue (name, description, entry_type, status, editable, removable, redundant, db_access, inserted_at, updated_at)
    SELECT 'PossibleExcludedProvider', '#{@description}', 'Default Rule', 'Active', false, false, false, true, now(), now()
    WHERE EXISTS (SELECT 1 FROM rule_catalogue WHERE name = 'ExcludedProvider')
    ON CONFLICT (name) DO NOTHING
    """)
  end

  def down do
    execute("DELETE FROM rule_catalogue WHERE name = 'PossibleExcludedProvider'")
    execute("DROP INDEX nppes_providers_individual_state_name_index")
    drop(index(:leie_exclusions, [:matched_npi]))

    alter table(:leie_exclusions) do
      remove(:matched_npi)
    end
  end
end
