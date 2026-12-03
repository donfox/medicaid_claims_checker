defmodule MedicaidClaimsCheckerWeb.DecisionsExportController do
  @moduledoc """
  The decisions report download, `/reviews/decisions.csv?from=…&to=…`:
  every decision and sign-off recorded in the date range (see
  `MedicaidClaimsChecker.Reviews.DecisionsExport`). Asked for from the
  review queue page. Each export is written to the audit log, with its
  date range and row count, and the browser is told not to keep a copy.
  """
  use MedicaidClaimsCheckerWeb, :controller

  alias MedicaidClaimsChecker.Audit
  alias MedicaidClaimsChecker.Reviews.DecisionsExport

  def show(conn, params) do
    case DecisionsExport.parse_range(params["from"], params["to"]) do
      {:ok, from, to} ->
        {csv, rows} = DecisionsExport.csv(from, to)

        Audit.record(conn.assigns.current_scope.user, "reviews.exported",
          details: %{"from" => Date.to_iso8601(from), "to" => Date.to_iso8601(to), "rows" => rows}
        )

        conn
        |> put_resp_header("cache-control", "no-store")
        |> send_download({:binary, IO.iodata_to_binary(csv)},
          filename: "decisions_#{from}_to_#{to}.csv",
          content_type: "text/csv",
          charset: "utf-8"
        )

      {:error, message} ->
        conn
        |> put_flash(:error, "Decisions report: #{message}")
        |> redirect(to: ~p"/review")
    end
  end
end
