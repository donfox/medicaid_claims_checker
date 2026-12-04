defmodule MedicaidClaimsChecker.Repo.Migrations.AddUploadedByToBatches do
  use Ecto.Migration

  # Who uploaded each batch (docs/CLAIM_REVIEW.md, "Logging and audit"). Empty for
  # a scheduled fetch, and for batches made before this column existed.
  # No ON DELETE action, as for audit_events: a user who uploaded a batch
  # cannot be deleted.
  def change do
    alter table(:batches) do
      add(:uploaded_by_id, references(:users, on_delete: :nothing))
    end

    create(index(:batches, [:uploaded_by_id]))
  end
end
