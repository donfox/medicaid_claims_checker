defmodule MedicaidClaimsChecker.Repo.Migrations.ConnectExcludedProviderRule do
  use Ecto.Migration

  # The ExcludedProvider Default Rule now runs (Claims.check_excluded_providers),
  # reading leie_exclusions. Databases seeded earlier list it as Not connected;
  # this switches it on there, as the seeds now do for new databases.
  @description "Rejects claims whose provider NPI was on the OIG exclusion list (LEIE) on the date of service; matches by NPI only, which most LEIE entries lack"
  @old_description "Flags claims whose billing or servicing provider is on the OIG exclusion list (LEIE); needs the LEIE table"

  def up do
    execute("""
    UPDATE rule_catalogue
    SET status = 'Active', description = '#{@description}', updated_at = now()
    WHERE name = 'ExcludedProvider' AND status = 'Not connected'
    """)
  end

  def down do
    execute("""
    UPDATE rule_catalogue
    SET status = 'Not connected', description = '#{@old_description}', updated_at = now()
    WHERE name = 'ExcludedProvider'
    """)
  end
end
