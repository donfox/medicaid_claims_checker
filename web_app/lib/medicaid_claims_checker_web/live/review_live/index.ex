defmodule MedicaidClaimsCheckerWeb.ReviewLive.Index do
  @moduledoc """
  The review queue, `/review`: every claim the rules flagged or could not
  assess whose review is not final, across all batches (docs/CLAIM_REVIEW.md,
  "BA claim review"). Clearing Jobs History does not change it.

  A BA takes a claim ("Take") so others can see who is working on it, and
  can give it back ("Release"). The decision itself is made on the claim
  page. The queue shows nothing that names a member, so viewing it is not
  written to the audit log; taking and releasing claims are.
  """
  use MedicaidClaimsCheckerWeb, :live_view

  alias MedicaidClaimsChecker.Reviews
  alias MedicaidClaimsChecker.Reviews.{AuditSampleReport, DecisionsExport}
  alias MedicaidClaimsChecker.Accounts.User

  import MedicaidClaimsCheckerWeb.ClaimFormat, only: [format_time: 1, risk_class: 1]

  @state_labels %{
    "none" => "No decision yet",
    "open" => "Needs more information",
    "awaiting_sign_off" => "Awaiting sign-off",
    "returned" => "Referral returned",
    "reopen_requested" => "Reopening requested",
    "reopened" => "Reopened"
  }

  @impl true
  def mount(_params, _session, socket) do
    today = DateTime.now!("America/New_York") |> DateTime.to_date()

    {:ok,
     socket
     |> assign(:page_title, "Review queue")
     |> assign(:error, nil)
     |> assign(:export_from, Date.add(today, -30))
     |> assign(:export_to, today)
     |> load_audit_report(Date.add(today, -89), today)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    assigned = if params["assigned"] in Reviews.assignment_filters(), do: params["assigned"], else: "all"
    state = if params["state"] in Reviews.queue_states(), do: params["state"], else: nil
    reason = if params["reason"] in Reviews.queue_reasons(), do: params["reason"], else: nil

    {:noreply,
     socket
     |> assign(assigned: assigned, state_filter: state, reason_filter: reason)
     |> load()}
  end

  @impl true
  def handle_event("filter", params, socket) do
    {:noreply, push_patch(socket, to: queue_path(socket.assigns.assigned, params["state"], params["reason"]))}
  end

  def handle_event("audit_report", %{"from" => from, "to" => to}, socket) do
    case DecisionsExport.parse_range(from, to) do
      {:ok, from, to} ->
        {:noreply, load_audit_report(socket, from, to)}

      {:error, message} ->
        {:noreply, assign(socket, audit_from: from, audit_to: to, audit_error: message)}
    end
  end

  def handle_event("take", %{"id" => id}, socket) do
    case Reviews.assign(socket.assigns.current_user, String.to_integer(id)) do
      {:ok, _} -> {:noreply, socket |> assign(:error, nil) |> load()}
      {:error, message} -> {:noreply, socket |> assign(:error, message) |> load()}
    end
  end

  def handle_event("release", %{"id" => id}, socket) do
    case Reviews.release(socket.assigns.current_user, String.to_integer(id)) do
      :ok -> {:noreply, socket |> assign(:error, nil) |> load()}
      {:error, message} -> {:noreply, socket |> assign(:error, message) |> load()}
    end
  end

  defp load(socket) do
    user = socket.assigns.current_user
    queue =
      Reviews.list_queue(user,
        assigned: socket.assigns.assigned,
        state: socket.assigns.state_filter,
        reason: socket.assigns.reason_filter
      )

    socket
    |> assign(:queue, queue)
    |> assign(:counts, Reviews.queue_counts(user))
  end

  defp load_audit_report(socket, from, to) do
    assign(socket,
      audit_from: from,
      audit_to: to,
      audit_error: nil,
      audit_report: AuditSampleReport.summary(from, to)
    )
  end

  defp percent(fraction), do: :erlang.float_to_binary(fraction * 100, decimals: 1) <> "%"

  defp queue_path(assigned, state, reason) do
    params = [{"assigned", assigned}, {"state", state}, {"reason", reason}] |> Enum.reject(fn {k, v} -> v in [nil, ""] or (k == "assigned" and v == "all") end)
    ~p"/review?#{params}"
  end

  defp state_options, do: Enum.map(Reviews.queue_states(), &{@state_labels[&1], &1})

  @reason_labels %{"flagged" => "Flagged by the rules", "not_assessed" => "Not assessed", "random_audit" => "Random audit"}

  defp reason_options, do: Enum.map(Reviews.queue_reasons(), &{@reason_labels[&1], &1})

  defp state_text(%{state: :awaiting_sign_off, decision_user_id: id}, %User{id: id}),
    do: "Awaiting sign-off (your referral: another BA signs off)"

  defp state_text(%{state: :reopen_requested, reopen_user_id: id}, %User{id: id}),
    do: "Reopening requested (yours: another BA answers)"

  defp state_text(entry, _user), do: @state_labels[to_string(entry.state)]

  defp state_class(:none), do: "bg-gray-100 text-gray-800"
  defp state_class(:open), do: "bg-blue-100 text-blue-900"
  defp state_class(:awaiting_sign_off), do: "bg-amber-100 text-amber-900"
  defp state_class(:returned), do: "bg-purple-100 text-purple-900"
  defp state_class(:reopen_requested), do: "bg-amber-100 text-amber-900"
  defp state_class(:reopened), do: "bg-blue-100 text-blue-900"

  defp triggered_rules(findings), do: findings.matched_results |> Enum.map(& &1.rule) |> Enum.uniq()
end
