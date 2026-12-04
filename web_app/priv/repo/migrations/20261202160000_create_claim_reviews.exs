defmodule MedicaidClaimsChecker.Repo.Migrations.CreateClaimReviews do
  use Ecto.Migration

  # A BA's decisions on claims, and second-BA sign-offs of referrals
  # (docs/CLAIM_REVIEW.md, "BA claim review"). Rows are only ever added: a changed
  # decision is a new row, so the history stays intact. See
  # MedicaidClaimsChecker.Reviews.
  def up do
    create table(:claim_reviews) do
      # No ON DELETE action: a claim or user with reviews cannot be deleted.
      add(:edi_file_id, references(:edi_files, on_delete: :nothing), null: false)
      add(:user_id, references(:users, on_delete: :nothing), null: false)
      # "decision", or "sign_off" of a referral.
      add(:kind, :string, null: false)
      # A decision: problem_confirmed, legitimate, needs_more_info or
      # refer_for_investigation. A sign-off: signed_off or returned.
      add(:outcome, :string, null: false)
      # Why the claim was reviewed: flagged, not_assessed or random_audit.
      add(:reason, :string, null: false)
      # The referral a sign-off confirms or returns.
      add(:confirms_review_id, references(:claim_reviews, on_delete: :nothing))
      # Agree or disagree for each triggered rule: %{"rule name" => "agree"}.
      add(:rule_opinions, :map, null: false, default: %{})
      # Free text; it may mention a member, so the ML service's own login
      # will not be able to read it, nor the snapshot.
      add(:note, :text)
      # The findings (and later the ML scores) the BA saw when deciding.
      add(:snapshot, :map, null: false, default: %{})

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create(index(:claim_reviews, [:edi_file_id, :inserted_at]))
    create(index(:claim_reviews, [:user_id, :inserted_at]))
    create(index(:claim_reviews, [:outcome]))
    # One sign-off per referral, even when two BAs press the button at once.
    create(unique_index(:claim_reviews, [:confirms_review_id], where: "confirms_review_id IS NOT NULL"))

    create(
      constraint(:claim_reviews, :claim_reviews_kind_outcome,
        check: """
        (kind = 'decision'
          AND outcome IN ('problem_confirmed', 'legitimate', 'needs_more_info', 'refer_for_investigation')
          AND confirms_review_id IS NULL)
        OR (kind = 'sign_off'
          AND outcome IN ('signed_off', 'returned')
          AND confirms_review_id IS NOT NULL)
        """
      )
    )

    create(
      constraint(:claim_reviews, :claim_reviews_reason,
        check: "reason IN ('flagged', 'not_assessed', 'random_audit')"
      )
    )

    execute("""
    CREATE FUNCTION claim_reviews_append_only() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'claim_reviews rows cannot be changed or deleted';
    END;
    $$ LANGUAGE plpgsql
    """)

    execute("""
    CREATE TRIGGER claim_reviews_no_update_or_delete
    BEFORE UPDATE OR DELETE ON claim_reviews
    FOR EACH ROW EXECUTE FUNCTION claim_reviews_append_only()
    """)

    execute("""
    CREATE TRIGGER claim_reviews_no_truncate
    BEFORE TRUNCATE ON claim_reviews
    FOR EACH STATEMENT EXECUTE FUNCTION claim_reviews_append_only()
    """)
  end

  def down do
    drop(table(:claim_reviews))
    execute("DROP FUNCTION claim_reviews_append_only()")
  end
end
