defmodule MedicaidClaimsCheckerWeb.ClaimLive.Show do
  @moduledoc """
  The claim page, `/claims/:id`: one claim's summary, diagnosis codes,
  service lines and findings, for a BA reviewing it (docs/ML_PLAN.md, "BA
  claim review").

  The claim is loaded only once the browser's live connection is up, never
  in the first, plain HTML response. So every view of a claim writes exactly
  one `claim.viewed` row to the audit log, and nobody can fetch a claim's
  contents without one. (A dropped connection that reconnects counts as a
  new view.)

  Member names, ID, date of birth and address are hidden until the user
  reveals them, and "show original" displays the stored claim, which holds
  them too. Both are written to the audit log, and both are hidden again on
  the next visit.
  """
  use MedicaidClaimsCheckerWeb, :live_view

  alias MedicaidClaimsChecker.{Audit, Claims}
  alias MedicaidClaimsChecker.Claims.{ClaimView, Findings}

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    socket =
      socket
      |> assign(:page_title, "Claim")
      |> assign(:state, :loading)
      |> assign(:member, nil)
      |> assign(:original, nil)

    if connected?(socket), do: {:ok, load(socket, id)}, else: {:ok, socket}
  end

  defp load(socket, id) do
    case Claims.get_claim(id) do
      nil ->
        assign(socket, :state, :not_found)

      file ->
        Audit.record(socket.assigns.current_user, "claim.viewed",
          target: {"claim", file.id},
          details: %{"batch_id" => file.batch_id}
        )

        claim = file.json_output || %{}
        summary = ClaimView.summary(claim)

        socket
        |> assign(:state, :loaded)
        # Claims evaluated before October 2026 kept only the engine's report
        # (migration 20261003120000), so there is no claim to show.
        |> assign(:has_claim, claim != %{})
        |> assign(:page_title, "Claim #{summary.claim_id || file.id}")
        |> assign(:file, file)
        |> assign(:summary, summary)
        |> assign(:diagnosis_codes, ClaimView.diagnosis_codes(claim))
        |> assign(:service_lines, ClaimView.service_lines(claim))
        |> assign(:findings, Findings.from_report(file.evaluation_report, file.status))
    end
  end

  @impl true
  def handle_event("reveal_member", _params, %{assigns: %{state: :loaded, has_claim: true}} = socket) do
    file = socket.assigns.file
    Audit.record(socket.assigns.current_user, "claim.member_revealed", target: {"claim", file.id})
    {:noreply, assign(socket, :member, ClaimView.member(file.json_output || %{}))}
  end

  def handle_event("hide_member", _params, socket), do: {:noreply, assign(socket, :member, nil)}

  def handle_event("show_original", _params, %{assigns: %{state: :loaded, has_claim: true}} = socket) do
    file = socket.assigns.file
    Audit.record(socket.assigns.current_user, "claim.original_shown", target: {"claim", file.id})
    {:noreply, assign(socket, :original, ClaimView.original(file.json_output || %{}))}
  end

  def handle_event("hide_original", _params, socket), do: {:noreply, assign(socket, :original, nil)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # What the findings section says when no rule was triggered.
  defp no_findings_message(file, findings) do
    cond do
      file.status == "not_assessed" ->
        {:amber, "Not assessed: the rules engine could not check this claim. #{file.error_message}"}

      file.status == "translated" and file.batch.status == "failed" ->
        {:gray, "Evaluation did not run: the rules engine was unavailable when this batch was processed."}

      file.status == "translated" ->
        {:gray, "Not evaluated yet."}

      findings.not_checked != [] ->
        {:gray, "No rules triggered, but some rules could not be checked (below)."}

      true ->
        {:green, "No rules triggered."}
    end
  end

  defp risk_class("CriticalRisk"), do: "bg-red-100 text-red-800"
  defp risk_class("HighRisk"), do: "bg-orange-100 text-orange-800"
  defp risk_class("MediumRisk"), do: "bg-yellow-100 text-yellow-800"
  defp risk_class("LowRisk"), do: "bg-green-100 text-green-900"
  defp risk_class(_), do: "bg-gray-100 text-gray-800"

  defp action_class("REJECT"), do: "bg-red-200 text-red-800"
  defp action_class("FRAUD"), do: "bg-orange-200 text-orange-800"
  defp action_class("REVIEW"), do: "bg-yellow-200 text-yellow-800"
  defp action_class(_), do: "bg-gray-200 text-gray-700"

  defp format_time(nil), do: nil
  # The same zone and format as Jobs History.
  defp format_time(%DateTime{} = t),
    do: t |> DateTime.shift_zone!("America/New_York") |> Calendar.strftime("%b %d, %Y %I:%M %p %Z")

  defp or_dash(nil), do: "—"
  defp or_dash(value), do: value
end
