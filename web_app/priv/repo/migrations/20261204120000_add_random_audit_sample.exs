defmodule MedicaidClaimsChecker.Repo.Migrations.AddRandomAuditSample do
  use Ecto.Migration

  # The random audit sample (docs/CLAIM_REVIEW.md, "Random audit sample"):
  # a small random share of clean claims goes to the review queue, so BAs
  # can see what the rules miss.
  def change do
    alter table(:edi_files) do
      # When the claim was picked for the sample; empty if it never was.
      # Set once, when the claim is evaluated and comes out clean.
      add(:audit_sampled_at, :utc_datetime)
    end

    create(index(:edi_files, [:audit_sampled_at], where: "audit_sampled_at IS NOT NULL"))

    alter table(:app_settings) do
      # The share of clean claims picked, in percent (0 to 100). Empty means
      # the app's default (1%; 0 in the test environment).
      add(:audit_sample_percent, :decimal, precision: 5, scale: 2)
    end

    create(
      constraint(:app_settings, :app_settings_audit_sample_percent_range,
        check: "audit_sample_percent IS NULL OR (audit_sample_percent >= 0 AND audit_sample_percent <= 100)"
      )
    )
  end
end
