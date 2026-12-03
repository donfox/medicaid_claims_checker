defmodule MedicaidClaimsCheckerWeb.ReviewLive.Index do
  @moduledoc """
  The review queue, `/review`: every claim the rules flagged or could not
  assess whose review is not final, across all batches (docs/ML_PLAN.md,
  "BA claim review"). Clearing Jobs History does not change it.

  A BA takes a claim ("Take") so others can see who is working on it, and
  can give it back ("Release"). The decision itself is made on the claim
  page. The queue shows nothing that names a member, so viewing it is not
  written to the audit log; taking and releasing claims are.
  """
  use MedicaidClaimsCheckerWeb, :live_view

  alias MedicaidClaimsChecker.Reviews
  alias MedicaidClaimsChecker.Accounts.User

  @state_labels %{
    "none" => "No decision yet",
    "open" => "Needs more information",
    "awaiting_sign_off" => "Awaiting sign-off",
    "returned" => "Referral returned"
  }

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:page_title, "Review queue") |> assign(:error, nil)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    assigned = if params["assigned"] in Reviews.assignment_filters(), do: params["assigned"], else: "all"
    state = if params["state"] in Reviews.queue_states(), do: params["state"], else: nil

    {:noreply, socket |> assign(:assigned, assigned) |> assign(:state_filter, state) |> load()}
  end

  @impl true
  def handle_event("filter", %{"state" => state}, socket) do
    {:noreply, push_patch(socket, to: queue_path(socket.assigns.assigned, state))}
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
    queue = Reviews.list_queue(user, assigned: socket.assigns.assigned, state: socket.assigns.state_filter)

    socket
    |> assign(:queue, queue)
    |> assign(:counts, Reviews.queue_counts(user))
  end

  defp queue_path(assigned, state) do
    params = [{"assigned", assigned}, {"state", state}] |> Enum.reject(fn {k, v} -> v in [nil, ""] or (k == "assigned" and v == "all") end)
    ~p"/review?#{params}"
  end

  defp state_options, do: Enum.map(Reviews.queue_states(), &{@state_labels[&1], &1})

  defp state_text(%{state: :awaiting_sign_off, decision_user_id: id}, %User{id: id}),
    do: "Awaiting sign-off (your referral: another BA signs off)"

  defp state_text(entry, _user), do: @state_labels[to_string(entry.state)]

  defp state_class(:none), do: "bg-gray-100 text-gray-800"
  defp state_class(:open), do: "bg-blue-100 text-blue-900"
  defp state_class(:awaiting_sign_off), do: "bg-amber-100 text-amber-900"
  defp state_class(:returned), do: "bg-purple-100 text-purple-900"

  defp risk_class("CriticalRisk"), do: "bg-red-100 text-red-800"
  defp risk_class("HighRisk"), do: "bg-orange-100 text-orange-800"
  defp risk_class("MediumRisk"), do: "bg-yellow-100 text-yellow-800"
  defp risk_class("LowRisk"), do: "bg-green-100 text-green-900"
  defp risk_class(_), do: "bg-gray-100 text-gray-800"

  defp triggered_rules(findings), do: findings.matched_results |> Enum.map(& &1.rule) |> Enum.uniq()

  # The same zone and format as Jobs History and the claim page.
  defp format_time(%DateTime{} = t),
    do: t |> DateTime.shift_zone!("America/New_York") |> Calendar.strftime("%b %d, %Y %I:%M %p %Z")

  defp format_time(%NaiveDateTime{} = t), do: t |> DateTime.from_naive!("Etc/UTC") |> format_time()
end
