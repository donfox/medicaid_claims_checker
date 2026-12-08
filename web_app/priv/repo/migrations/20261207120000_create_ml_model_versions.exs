defmodule MedicaidClaimsChecker.Repo.Migrations.CreateMlModelVersions do
  use Ecto.Migration

  # One row per trained version of an ML Model (docs/ML_PLAN.md, Phase 2
  # step 6). Python training writes the row as `candidate`; a version becomes
  # `active` only after its model card is reviewed, and only one version of a
  # model may be active at a time. The web app owns the table; Python only
  # writes rows.
  def change do
    create table(:ml_model_versions) do
      # The catalogue name, e.g. BillingPatternAnomalyModel.
      add(:model_name, :string, null: false)
      add(:version, :integer, null: false)
      add(:status, :string, null: false, default: "candidate")
      # Calendar years of HHS spending data the version was trained on.
      add(:data_years, {:array, :integer}, null: false)
      add(:trained_on, :date, null: false)
      # The model file in ml_service/artifacts/ (out of git) and its SHA-256,
      # so a file can be checked against the version that names it.
      add(:artifact, :string, null: false)
      add(:artifact_sha256, :string, null: false)
      # The model card in git, e.g. docs/models/billing-pattern-anomaly-v1.md.
      add(:model_card, :string, null: false)
      # Everything needed to rebuild it: input files and their hashes, seed,
      # library versions, feature settings.
      add(:settings, :map, null: false, default: %{})
      # Aggregate test results (counts and rates only, never a provider).
      add(:results, :map, null: false, default: %{})

      timestamps(type: :utc_datetime)
    end

    create(unique_index(:ml_model_versions, [:model_name, :version]))

    create(
      unique_index(:ml_model_versions, [:model_name],
        where: "status = 'active'",
        name: :ml_model_versions_one_active_per_model
      )
    )

    create(
      constraint(:ml_model_versions, :ml_model_versions_status,
        check: "status IN ('candidate', 'active', 'retired')"
      )
    )

    create(constraint(:ml_model_versions, :ml_model_versions_version_positive, check: "version > 0"))
  end
end
