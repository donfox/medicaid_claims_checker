defmodule MedicaidClaimsChecker.Repo.Migrations.CreateClaimAssignments do
  use Ecto.Migration

  # Which BA has taken a claim from the review queue (docs/CLAIM_REVIEW.md, "BA
  # claim review"). At most one BA per claim. Unlike claim_reviews, a row is
  # deleted when the BA releases the claim: the audit log keeps the history
  # (claim.assigned / claim.released).
  def change do
    create table(:claim_assignments) do
      add(:edi_file_id, references(:edi_files, on_delete: :delete_all), null: false)
      # No ON DELETE action: a user with assigned claims cannot be deleted.
      add(:user_id, references(:users, on_delete: :nothing), null: false)

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(unique_index(:claim_assignments, [:edi_file_id]))
    create(index(:claim_assignments, [:user_id]))
  end
end
