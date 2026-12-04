defmodule MedicaidClaimsChecker.Repo.Migrations.CreateAuditEvents do
  use Ecto.Migration

  # The audit log: one row per action, only ever added (docs/CLAIM_REVIEW.md,
  # "Logging and audit", item 1). See MedicaidClaimsChecker.Audit.
  def up do
    create table(:audit_events) do
      # Who did it; empty for an action with nobody logged in (a failed login).
      # No ON DELETE action: a user with audit rows cannot be deleted.
      add(:user_id, references(:users, on_delete: :nothing))
      add(:action, :string, null: false)
      add(:target_type, :string)
      add(:target_id, :string)
      # Never member or claim contents, passwords or credentials.
      add(:details, :map, null: false, default: %{})
      # The browser's address, for actions that arrive as an HTTP request.
      add(:ip, :string)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(index(:audit_events, [:inserted_at]))
    create(index(:audit_events, [:user_id, :inserted_at]))
    create(index(:audit_events, [:target_type, :target_id]))
    create(index(:audit_events, [:action]))

    # Rows are only ever added: the database refuses changes and deletions,
    # whatever the app's code does.
    execute("""
    CREATE FUNCTION audit_events_append_only() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'audit_events rows cannot be changed or deleted';
    END;
    $$ LANGUAGE plpgsql
    """)

    execute("""
    CREATE TRIGGER audit_events_no_update_or_delete
    BEFORE UPDATE OR DELETE ON audit_events
    FOR EACH ROW EXECUTE FUNCTION audit_events_append_only()
    """)

    execute("""
    CREATE TRIGGER audit_events_no_truncate
    BEFORE TRUNCATE ON audit_events
    FOR EACH STATEMENT EXECUTE FUNCTION audit_events_append_only()
    """)
  end

  def down do
    drop(table(:audit_events))
    execute("DROP FUNCTION audit_events_append_only()")
  end
end
