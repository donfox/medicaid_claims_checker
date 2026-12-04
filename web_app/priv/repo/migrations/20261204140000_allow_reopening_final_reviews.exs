defmodule MedicaidClaimsChecker.Repo.Migrations.AllowReopeningFinalReviews do
  use Ecto.Migration

  # Reopening a final review (docs/CLAIM_REVIEW.md, "Reopening a final
  # review"): a BA asks with a note (kind "reopen", pointing at the review
  # that made the claim final), and a second BA approves or refuses it (kind
  # "reopen_sign_off", pointing at the request). Rows are still only ever
  # added; this changes the allowed values, not any row.
  def up do
    drop(constraint(:claim_reviews, :claim_reviews_kind_outcome))

    create(
      constraint(:claim_reviews, :claim_reviews_kind_outcome,
        check: """
        (kind = 'decision'
          AND outcome IN ('problem_confirmed', 'legitimate', 'needs_more_info', 'refer_for_investigation')
          AND confirms_review_id IS NULL)
        OR (kind = 'sign_off'
          AND outcome IN ('signed_off', 'returned')
          AND confirms_review_id IS NOT NULL)
        OR (kind = 'reopen'
          AND outcome = 'reopen_requested'
          AND confirms_review_id IS NOT NULL)
        OR (kind = 'reopen_sign_off'
          AND outcome IN ('reopen_approved', 'reopen_refused')
          AND confirms_review_id IS NOT NULL)
        """
      )
    )

    # One answer per referral or reopen request. A final review can be asked
    # about again after a refusal, so reopen requests are not unique.
    drop(index(:claim_reviews, [:confirms_review_id], name: :claim_reviews_confirms_review_id_index))

    create(
      unique_index(:claim_reviews, [:confirms_review_id],
        name: :claim_reviews_confirms_review_id_index,
        where: "confirms_review_id IS NOT NULL AND kind IN ('sign_off', 'reopen_sign_off')"
      )
    )
  end

  def down do
    drop(index(:claim_reviews, [:confirms_review_id], name: :claim_reviews_confirms_review_id_index))

    create(
      unique_index(:claim_reviews, [:confirms_review_id],
        name: :claim_reviews_confirms_review_id_index,
        where: "confirms_review_id IS NOT NULL"
      )
    )

    drop(constraint(:claim_reviews, :claim_reviews_kind_outcome))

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
  end
end
