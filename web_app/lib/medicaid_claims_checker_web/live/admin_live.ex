defmodule MedicaidClaimsCheckerWeb.AdminLive do
  use MedicaidClaimsCheckerWeb, :live_view

  alias MedicaidClaimsChecker.{Accounts, Audit, Reviews}
  alias MedicaidClaimsCheckerWeb.AdminLive.{AuditPanel, LeiePanel, NppesPanel}

  alias MedicaidClaimsCheckerWeb.UserAuth

  # The router's live_session runs UserAuth's :require_admin on every mount.

  # The LiveDashboard (system monitor) exists only where dev routes are
  # compiled (development), so its link is shown only there.
  @dev_dashboard? Application.compile_env(:medicaid_claims_checker, :dev_routes, false)

  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:registration_open, Accounts.registration_open?())
     |> assign(:audit_sample_percent, Reviews.audit_sample_percent())
     |> assign(:audit_sample_error, nil)
     |> assign(:users, Accounts.list_users())
     |> assign(:password_link, nil)
     |> assign(:dev_dashboard?, @dev_dashboard?)
     |> NppesPanel.assign_defaults()
     |> LeiePanel.assign_defaults()
     |> AuditPanel.assign_defaults()}
  end

  def handle_info(message, socket) do
    cond do
      NppesPanel.message?(message) -> NppesPanel.handle_info(message, socket)
      LeiePanel.message?(message) -> LeiePanel.handle_info(message, socket)
      true -> {:noreply, socket}
    end
  end

  @nppes_events NppesPanel.events()
  @leie_events LeiePanel.events()
  @audit_events AuditPanel.events()

  def handle_event(event, params, socket) when event in @audit_events do
    case assert_admin(socket) do
      :ok -> AuditPanel.handle_event(event, params, socket)
      :error -> {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  # Every other event is an admin action; the Audit Log then shows it.
  def handle_event(event, params, socket) do
    {:noreply, socket} = admin_action(event, params, socket)
    {:noreply, AuditPanel.reload(socket)}
  end

  defp admin_action(event, params, socket) when event in @nppes_events do
    case assert_admin(socket) do
      :ok -> NppesPanel.handle_event(event, params, socket)
      :error -> {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  defp admin_action(event, params, socket) when event in @leie_events do
    case assert_admin(socket) do
      :ok -> LeiePanel.handle_event(event, params, socket)
      :error -> {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  defp admin_action("toggle_registration", _params, socket) do
    with :ok <- assert_admin(socket) do
      new_state = !socket.assigns.registration_open
      {:ok, _} = Accounts.set_registration_open(new_state)
      Audit.record(socket.assigns.current_user, "admin.registration_changed", details: %{"open" => new_state})
      {:noreply, assign(socket, :registration_open, new_state)}
    else
      _ -> {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  defp admin_action("set_audit_sample", %{"percent" => value}, socket) do
    with :ok <- assert_admin(socket) do
      old = socket.assigns.audit_sample_percent

      case Reviews.set_audit_sample_percent(String.trim(value)) do
        {:ok, new} ->
          Audit.record(socket.assigns.current_user, "admin.audit_sample_changed",
            details: %{"from_percent" => Decimal.to_string(old), "to_percent" => Decimal.to_string(new)}
          )

          {:noreply,
           socket
           |> assign(audit_sample_percent: new, audit_sample_error: nil)
           |> put_flash(:info, "Random audit sample set to #{percent_text(new)}.")}

        {:error, message} ->
          {:noreply, assign(socket, :audit_sample_error, message)}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  defp admin_action("toggle_active", %{"id" => id}, socket) do
    with :ok <- assert_admin(socket),
         {user_id, ""} <- Integer.parse(id) do
      current_user = socket.assigns.current_user
      user = Accounts.get_user!(user_id)

      if user.id == current_user.id do
        {:noreply, put_flash(socket, :error, "You cannot deactivate your own account.")}
      else
        new_state = !user.active
        tokens = Accounts.session_tokens(user)
        {:ok, _} = Accounts.set_user_active(user, new_state)

        Audit.record(current_user, "admin.user_active_changed",
          target: {"user", user.id},
          details: %{"active" => new_state}
        )

        # A deactivated user's open pages close; their sessions are gone.
        if not new_state, do: UserAuth.disconnect_sessions(tokens)
        {:noreply, assign(socket, :users, Accounts.list_users())}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  defp admin_action("toggle_admin", %{"id" => id}, socket) do
    with :ok <- assert_admin(socket),
         {user_id, ""} <- Integer.parse(id) do
      current_user = socket.assigns.current_user
      user = Accounts.get_user!(user_id)

      if user.id == current_user.id do
        {:noreply, put_flash(socket, :error, "You cannot change your own admin status.")}
      else
        new_state = !user.is_admin
        {:ok, _} = Accounts.set_user_admin(user, new_state)

        Audit.record(current_user, "admin.user_admin_changed",
          target: {"user", user.id},
          details: %{"admin" => new_state}
        )

        # Their open pages reconnect and mount again with the new rights.
        UserAuth.disconnect_sessions(Accounts.session_tokens(user))
        {:noreply, assign(socket, :users, Accounts.list_users())}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  # For accounts made before password registration, which have no password,
  # and for users who have forgotten theirs. The app sends no email, so the
  # link is shown here for the admin to give the user.
  defp admin_action("create_password_link", %{"id" => id}, socket) do
    with :ok <- assert_admin(socket),
         {user_id, ""} <- Integer.parse(id) do
      user = Accounts.get_user!(user_id)

      {:ok, link} = Accounts.create_password_setup_link(user, &url(~p"/users/set-password/#{&1}"))
      Audit.record(socket.assigns.current_user, "admin.password_link_created", target: {"user", user.id})
      {:noreply, assign(socket, :password_link, %{email: user.email, url: link})}
    else
      _ -> {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  # Checked against the database, not the user as loaded when the page
  # opened: rights removed since then apply to the next click.
  defp assert_admin(socket) do
    case socket.assigns[:current_user] && Accounts.get_user(socket.assigns.current_user.id) do
      %{active: true, is_admin: true} -> :ok
      _ -> :error
    end
  end

  def render(assigns) do
    ~H"""
    <div class="px-4 py-6 sm:px-6 sm:py-8 lg:px-8 xl:px-28 xl:py-10">
      <div class="mx-auto max-w-7xl space-y-8">
        <.header>Admin Settings</.header>

        <div
          :if={Phoenix.Flash.get(@flash, :error)}
          role="alert"
          class="p-4 bg-red-100 border border-red-300 rounded-lg"
        >
          <p class="text-sm text-red-900 font-semibold">{Phoenix.Flash.get(@flash, :error)}</p>
        </div>

        <div
          :if={Phoenix.Flash.get(@flash, :info)}
          role="alert"
          aria-live="polite"
          class="p-4 bg-blue-100 border border-blue-300 rounded-lg"
        >
          <p class="text-sm text-blue-900">{Phoenix.Flash.get(@flash, :info)}</p>
        </div>

        <div
          :if={@password_link}
          id="password-link"
          role="alert"
          class="p-4 bg-blue-100 border border-blue-300 rounded-lg space-y-2"
        >
          <p class="text-sm text-blue-900">
            Password link for <span class="font-semibold">{@password_link.email}</span>.
            Give it to them; it works once and expires in {Accounts.UserToken.password_setup_validity_in_days()} days.
          </p>
          <input
            type="text"
            readonly
            value={@password_link.url}
            class="w-full rounded border border-blue-300 bg-white px-2 py-1 font-mono text-sm"
          />
        </div>

        <%!-- System: development tools only --%>
        <div :if={@dev_dashboard?}>
          <h2 class="text-lg font-semibold mb-3">System</h2>
          <div
            id="system-monitor"
            class="flex items-center justify-between rounded border p-4"
          >
            <div>
              <p class="font-semibold">System monitor</p>
              <p class="text-sm text-gray-600">
                Phoenix LiveDashboard: memory, processes, request and database timings, logs.
                Development only. Its "← Back to Admin" menu item returns here.
              </p>
            </div>
            <%!-- Link to /home, not the bare /dev/dashboard: that forwards to /home
                 with a new history entry, so Back would land on it and be
                 forwarded again, never reaching Admin. --%>
            <a href="/dev/dashboard/home" class="btn btn-soft">
              Open system monitor
            </a>
          </div>
        </div>

        <NppesPanel.panel
          nppes_config={@nppes_config}
          nppes_refreshing={@nppes_refreshing}
          nppes_provider_count={@nppes_provider_count}
          nppes_form_error={@nppes_form_error}
          nppes_rows_imported={@nppes_rows_imported}
          nppes_elapsed_display={@nppes_elapsed_display}
        />

        <LeiePanel.panel
          leie_config={@leie_config}
          leie_refreshing={@leie_refreshing}
          leie_listed_count={@leie_listed_count}
          leie_with_npi_count={@leie_with_npi_count}
          leie_form_error={@leie_form_error}
        />

        <%!-- Claim review: the random audit sample (docs/CLAIM_REVIEW.md) --%>
        <div>
          <h2 class="text-lg font-semibold mb-3">Claim review</h2>
          <div id="audit-sample" class="rounded border p-4 space-y-3">
            <div>
              <p class="font-semibold">Random audit sample</p>
              <p class="text-sm text-gray-600">
                Each clean claim (no rule triggered) has this chance of being sent to the
                review queue as a random audit when its batch is evaluated, so BAs can see
                what the rules miss. Now
                <span id="audit-sample-current" class="font-semibold">{percent_text(@audit_sample_percent)}</span>.
                0% stops the sample; claims already picked stay in the queue.
              </p>
            </div>
            <form id="audit-sample-form" phx-submit="set_audit_sample" class="flex flex-wrap items-end gap-3">
              <div>
                <label for="audit-sample-percent" class="block text-sm text-gray-800">Percent of clean claims</label>
                <input
                  id="audit-sample-percent"
                  type="number"
                  name="percent"
                  min="0"
                  max="100"
                  step="0.01"
                  required
                  value={Decimal.to_string(@audit_sample_percent)}
                  class="input input-bordered w-32"
                />
              </div>
              <button type="submit" class="btn btn-soft">Save</button>
            </form>
            <p :if={@audit_sample_error} id="audit-sample-error" role="alert" class="text-sm text-red-700">
              {@audit_sample_error}
            </p>
          </div>
        </div>

        <%!-- Users: who may join (registration), then every account --%>
        <div>
          <h2 class="text-lg font-semibold mb-3">Users</h2>
          <div
            id="registration"
            class="mb-3 flex items-center justify-between gap-4 rounded border p-4"
          >
            <div>
              <p class="font-semibold">User Registration</p>
              <p :if={@registration_open} class="text-sm text-gray-600">
                <span class="font-semibold text-red-700">Open:</span>
                anyone who can reach the app can create an account right now.
              </p>
              <p :if={!@registration_open} class="text-sm text-gray-600">
                <span class="font-semibold">Closed:</span>
                nobody can create an account. To add people, open it, let them
                register, then close it again.
              </p>
            </div>
            <button
              phx-click="toggle_registration"
              class={"btn shrink-0 #{if @registration_open, do: "btn-success", else: "btn-error"}"}
            >
              {if @registration_open, do: "Open — click to close", else: "Closed — click to open"}
            </button>
          </div>
          <div class="overflow-x-auto rounded border">
            <table class="table w-full">
              <thead>
                <tr>
                  <th>Name</th>
                  <th>Email</th>
                  <th>Joined</th>
                  <th>Status</th>
                  <th>Role</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={user <- @users}>
                  <td class="whitespace-nowrap">{user.first_name} {user.last_name}</td>
                  <td class="font-mono text-sm">{user.email}</td>
                  <td class="text-sm text-gray-600 whitespace-nowrap">
                    {Calendar.strftime(user.inserted_at, "%b %d, %Y")}
                  </td>
                  <td>
                    <span class={"badge #{if user.active, do: "badge-success", else: "badge-error"}"}>
                      {if user.active, do: "Active", else: "Inactive"}
                    </span>
                    <span :if={is_nil(user.hashed_password)} class="badge badge-warning badge-outline">
                      No password
                    </span>
                  </td>
                  <td>
                    <span class={"badge #{if user.is_admin, do: "badge-warning", else: "badge-ghost"}"}>
                      {if user.is_admin, do: "Admin", else: "User"}
                    </span>
                  </td>
                  <td class="flex flex-wrap gap-2 justify-end">
                    <button
                      id={"create-password-link-#{user.id}"}
                      phx-click="create_password_link"
                      phx-value-id={user.id}
                      class="btn btn-sm btn-primary btn-soft"
                      disabled={!user.active}
                      title={if !user.active, do: "Activate the account first"}
                    >
                      Create password link
                    </button>
                    <button
                      phx-click="toggle_active"
                      phx-value-id={user.id}
                      class={"btn btn-sm #{if user.active, do: "btn-error btn-soft", else: "btn-success btn-soft"}"}
                      disabled={user.id == @current_user.id}
                    >
                      {if user.active, do: "Deactivate", else: "Activate"}
                    </button>
                    <button
                      phx-click="toggle_admin"
                      phx-value-id={user.id}
                      class="btn btn-sm btn-soft"
                      disabled={user.id == @current_user.id}
                    >
                      {if user.is_admin, do: "Remove admin", else: "Make admin"}
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>

        <AuditPanel.panel
          audit_events={@audit_events}
          audit_user_id={@audit_user_id}
          users={@users}
        />
      </div>
    </div>
    """
  end

  defp percent_text(%Decimal{} = percent), do: "#{percent |> Decimal.normalize() |> Decimal.to_string(:normal)}%"
end
