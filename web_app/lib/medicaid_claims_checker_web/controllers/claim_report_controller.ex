defmodule MedicaidClaimsCheckerWeb.ClaimReportController do
  @moduledoc """
  The claim report, `/claims/:id/report`: one claim on a page made for
  printing or saving as PDF (docs/CLAIM_REVIEW.md, "BA claim review").

  It holds the claim's findings, its full review history and the claim's
  details, but leaves out member names, IDs, dates of birth and addresses:
  the member shows only as sex and age, as on the claim page before a
  reveal. BAs' notes are included as written. Each report opened is
  written to the audit log, and the browser is told not to keep a copy.
  """
  use MedicaidClaimsCheckerWeb, :controller

  alias MedicaidClaimsChecker.{Audit, Claims, Reviews}
  alias MedicaidClaimsChecker.Claims.{ClaimView, Findings}

  def show(conn, %{"id" => id}) do
    conn = put_resp_header(conn, "cache-control", "no-store")

    case Claims.get_claim(id) do
      nil ->
        conn
        |> put_status(:not_found)
        |> render(:not_found, page_title: "Claim not found")

      file ->
        user = conn.assigns.current_scope.user

        Audit.record(user, "claim.report_viewed",
          target: {"claim", file.id},
          details: %{"batch_id" => file.batch_id}
        )

        claim = file.json_output || %{}
        summary = ClaimView.summary(claim)
        reviews = Reviews.list_for_claim(file.id)

        render(conn, :show,
          page_title: "Claim report #{summary.claim_id || file.id}",
          file: file,
          has_claim: claim != %{},
          summary: summary,
          diagnosis_codes: ClaimView.diagnosis_codes(claim),
          service_lines: ClaimView.service_lines(claim),
          findings: Findings.from_report(file.evaluation_report, file.status),
          reviews: reviews,
          review_status: Reviews.status(reviews),
          review_reason: Reviews.review_reason(file),
          generated_by: user,
          generated_at: DateTime.utc_now()
        )
    end
  end
end
