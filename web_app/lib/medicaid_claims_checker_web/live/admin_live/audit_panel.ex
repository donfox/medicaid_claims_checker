defmodule MedicaidClaimsCheckerWeb.AdminLive.AuditPanel do
  @moduledoc """
  The Audit Log panel on the Admin page: the most recent audit events,
  newest first, with a filter by user.

  Like `NppesPanel`, it is not a LiveComponent: `AdminLive` calls
  `assign_defaults/1` in mount, passes its events to `handle_event/3`, and
  renders `panel/1`.
  """
  use MedicaidClaimsCheckerWeb, :html

  alias MedicaidClaimsChecker.Audit

  @limit 50
  @events ~w(refresh_audit_log filter_audit_log)

  @doc "The event names this panel handles."
  def events, do: @events

  def assign_defaults(socket) do
    socket
    |> assign(:audit_user_id, nil)
    |> load_events()
  end

  def handle_event("refresh_audit_log", _params, socket) do
    {:noreply, load_events(socket)}
  end

  def handle_event("filter_audit_log", %{"user_id" => user_id}, socket) do
    user_id =
      case Integer.parse(user_id || "") do
        {id, ""} -> id
        _ -> nil
      end

    {:noreply, socket |> assign(:audit_user_id, user_id) |> load_events()}
  end

  @doc "Reloads the events, keeping the filter."
  def reload(socket), do: load_events(socket)

  defp load_events(socket) do
    events =
      try do
        Audit.list_recent(limit: @limit, user_id: socket.assigns.audit_user_id)
      rescue
        _ -> []
      end

    assign(socket, :audit_events, events)
  end

  attr(:audit_events, :list, required: true)
  attr(:audit_user_id, :any, default: nil)
  attr(:users, :list, required: true)

  def panel(assigns) do
    assigns = assign(assigns, :limit, @limit)

    ~H"""
    <div id="audit-log">
      <h2 class="text-lg font-semibold mb-3">Audit Log</h2>
      <div class="rounded border p-4 space-y-3">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <p class="text-sm text-gray-600">
            Who did what, newest first: logins, account and admin changes, rule
            changes and uploads. Rows can't be changed or deleted. Shows the last {@limit}.
          </p>
          <div class="flex items-center gap-2">
            <form phx-change="filter_audit_log" id="audit-filter">
              <select name="user_id" class="select select-sm" aria-label="Filter by user">
                <option value="">All users</option>
                <option
                  :for={user <- @users}
                  value={user.id}
                  selected={@audit_user_id == user.id}
                >
                  {user.first_name} {user.last_name}
                </option>
              </select>
            </form>
            <button phx-click="refresh_audit_log" class="btn btn-sm btn-soft">Refresh</button>
          </div>
        </div>

        <p :if={@audit_events == []} class="text-sm text-gray-600">No events yet.</p>

        <div :if={@audit_events != []} class="overflow-x-auto">
          <table class="table table-sm w-full">
            <thead>
              <tr>
                <th>When (ET)</th>
                <th>User</th>
                <th>Action</th>
                <th>Target</th>
                <th>Details</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={event <- @audit_events} id={"audit-event-#{event.id}"}>
                <td class="whitespace-nowrap text-sm">{format_time(event.inserted_at)}</td>
                <td class="whitespace-nowrap text-sm">{user_label(event.user)}</td>
                <td class="text-sm">{Audit.action_label(event.action)}</td>
                <td class="whitespace-nowrap text-sm font-mono">{target_label(event)}</td>
                <td class="text-xs font-mono max-w-md truncate" title={details_label(event)}>
                  {details_label(event)}
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </div>
    """
  end

  defp format_time(datetime) do
    datetime
    |> DateTime.shift_zone!("America/New_York")
    |> Calendar.strftime("%b %d, %Y %I:%M:%S %p")
  end

  defp user_label(nil), do: "—"
  defp user_label(user), do: "#{user.first_name} #{user.last_name}"

  defp target_label(%{target_type: nil}), do: ""
  defp target_label(%{target_type: type, target_id: id}), do: "#{type} #{id}"

  defp details_label(%{details: details, ip: ip}) do
    parts =
      details
      |> Enum.sort()
      |> Enum.map(fn {key, value} -> "#{key}: #{format_value(value)}" end)

    parts = if ip, do: parts ++ ["ip: #{ip}"], else: parts
    Enum.join(parts, "; ")
  end

  defp format_value(value) when is_binary(value), do: value
  defp format_value(nil), do: "none"
  defp format_value(value) when is_map(value), do: Jason.encode!(value)
  defp format_value(value), do: to_string(value)
end
