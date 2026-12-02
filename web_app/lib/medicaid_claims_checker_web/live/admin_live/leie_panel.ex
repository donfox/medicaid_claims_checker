defmodule MedicaidClaimsCheckerWeb.AdminLive.LeiePanel do
  @moduledoc """
  The LEIE Exclusion List panel on the Admin page: refresh status and
  settings for the OIG List of Excluded Individuals/Entities.

  Like `NppesPanel`, it is not a LiveComponent: `AdminLive` calls
  `assign_defaults/1` in mount, passes LEIE messages to `handle_info/2` and
  LEIE events to `handle_event/3`, and renders `panel/1`.
  """
  use MedicaidClaimsCheckerWeb, :html

  alias MedicaidClaimsChecker.{Audit, Leie}
  alias MedicaidClaimsCheckerWeb.AdminLive.NppesPanel

  @events ~w(leie_refresh_now toggle_leie_auto_refresh save_leie_config)

  @doc "The event names this panel handles."
  def events, do: @events

  @doc "True for PubSub messages this panel handles."
  def message?({:leie_status, _}), do: true
  def message?({:leie_config_updated, _}), do: true
  def message?(_), do: false

  ## Mount

  def assign_defaults(socket) do
    if Phoenix.LiveView.connected?(socket),
      do: Phoenix.PubSub.subscribe(MedicaidClaimsChecker.PubSub, Leie.topic())

    socket
    |> assign(:leie_refreshing, safe_get_status().refreshing)
    |> assign(:leie_form_error, nil)
    |> assign_counts()
  end

  defp assign_counts(socket) do
    socket
    |> assign(:leie_config, safe_get_config())
    |> assign(:leie_listed_count, safe_count(&Leie.listed_count/0))
    |> assign(:leie_with_npi_count, safe_count(&Leie.listed_with_npi_count/0))
  end

  ## Messages

  def handle_info({:leie_status, %{status: :running}}, socket) do
    {:noreply, socket |> assign(:leie_refreshing, true) |> assign_counts()}
  end

  def handle_info({:leie_status, _payload}, socket) do
    {:noreply, socket |> assign(:leie_refreshing, false) |> assign_counts()}
  end

  def handle_info({:leie_config_updated, _config}, socket) do
    {:noreply, assign(socket, :leie_config, safe_get_config())}
  end

  ## Events

  def handle_event("leie_refresh_now", _params, socket) do
    Leie.refresh_now()
    Audit.record(socket.assigns.current_user, "leie.refresh_started")
    {:noreply, socket |> Phoenix.LiveView.clear_flash() |> assign(:leie_refreshing, true)}
  end

  def handle_event("toggle_leie_auto_refresh", _params, socket) do
    case Leie.update_refresh_config(%{auto_refresh: !socket.assigns.leie_config.auto_refresh}) do
      {:ok, updated} ->
        record_settings(socket, %{auto_refresh: updated.auto_refresh})
        {:noreply, assign(socket, :leie_config, updated)}

      {:error, _} ->
        {:noreply, assign(socket, :leie_form_error, "Could not update auto-refresh.")}
    end
  end

  def handle_event("save_leie_config", %{"leie" => params}, socket) do
    interval =
      case Integer.parse(params["interval_seconds"] || "") do
        {n, _} -> n
        :error -> nil
      end

    attrs =
      %{interval_seconds: interval, download_url: String.trim(params["download_url"] || "")}
      |> Enum.reject(fn {_k, v} -> is_nil(v) or v == "" end)
      |> Map.new()

    case Leie.update_refresh_config(attrs) do
      {:ok, updated} ->
        record_settings(socket, attrs)

        {:noreply,
         socket
         |> assign(:leie_config, updated)
         |> assign(:leie_form_error, nil)
         |> Phoenix.LiveView.put_flash(:info, "LEIE settings saved.")}

      {:error, changeset} ->
        message =
          Enum.map_join(changeset.errors, ", ", fn {field, {error, _}} -> "#{field} #{error}" end)

        {:noreply, assign(socket, :leie_form_error, message)}
    end
  end

  ## Markup

  attr :leie_config, :map, required: true
  attr :leie_refreshing, :boolean, required: true
  attr :leie_listed_count, :integer, required: true
  attr :leie_with_npi_count, :integer, required: true
  attr :leie_form_error, :string, default: nil

  def panel(assigns) do
    ~H"""
    <section id="leie-panel" class="bg-white border border-gray-200 shadow-md rounded-lg">
      <div class="px-4 py-3 border-b border-gray-200">
        <div class="flex flex-wrap items-center justify-between gap-3">
          <div>
            <h2 class="text-lg font-semibold text-gray-900">LEIE Exclusion List</h2>
            <p class="text-xs text-gray-800 mt-1">
              Monthly refresh of the OIG list of providers excluded from Medicaid
              and other federal healthcare programs
            </p>
          </div>
          <div :if={@leie_refreshing} id="leie-progress" class="flex items-center gap-2">
            <span class="relative flex h-3 w-3">
              <span class="animate-ping absolute inline-flex h-full w-full rounded-full bg-yellow-400 opacity-75">
              </span>
              <span class="relative inline-flex rounded-full h-3 w-3 bg-yellow-500"></span>
            </span>
            <span class="text-sm font-semibold text-yellow-900">Loading the LEIE...</span>
          </div>
          <div :if={!@leie_refreshing} class="flex items-center gap-3">
            <%= case @leie_config.last_status do %>
              <% "completed" -> %>
                <span class="px-2 py-1 text-xs bg-green-100 text-green-900 rounded font-medium">
                  Up to date
                </span>
              <% "failed" -> %>
                <span class="px-2 py-1 text-xs bg-red-100 text-red-800 rounded font-medium">
                  Failed
                </span>
              <% _ -> %>
                <span class="px-2 py-1 text-xs bg-gray-200 text-gray-800 rounded font-medium">
                  Never refreshed
                </span>
            <% end %>
            <span id="leie-counts" class="text-xs text-gray-800">
              {NppesPanel.time_ago(@leie_config.last_refresh_at)} &middot; {NppesPanel.format_number(
                @leie_listed_count
              )} exclusions, {NppesPanel.format_number(@leie_with_npi_count)} with an NPI
            </span>
            <button
              type="button"
              id="leie-refresh-now"
              phx-click="leie_refresh_now"
              class="px-3 py-1.5 text-xs font-medium rounded bg-blue-700 hover:bg-blue-800 text-white cursor-pointer"
            >
              Refresh Now
            </button>
          </div>
        </div>
      </div>

      <div
        :if={!@leie_refreshing and @leie_config.last_status == "failed" and @leie_config.last_error}
        class="px-4 py-3 bg-red-50 border-t border-b border-red-300"
      >
        <div class="flex items-start gap-2">
          <.icon name="hero-exclamation-triangle" class="w-5 h-5 text-red-700 mt-0.5 shrink-0" />
          <div>
            <p class="text-sm font-semibold text-red-900">LEIE refresh failed</p>
            <p class="text-sm text-red-800 mt-1">{@leie_config.last_error}</p>
          </div>
        </div>
      </div>

      <div class="p-4">
        <.form for={%{}} phx-submit="save_leie_config" id="leie-config-form" class="space-y-4">
          <div class="grid grid-cols-1 md:grid-cols-[auto_1fr_2fr] gap-4 items-start">
            <div>
              <label class="block text-sm font-medium text-gray-900 mb-2">Auto-refresh</label>
              <div class="flex items-center h-[38px]">
                <button
                  type="button"
                  id="leie-auto-refresh-toggle"
                  phx-click="toggle_leie_auto_refresh"
                  aria-pressed={to_string(@leie_config.auto_refresh)}
                  aria-label="Auto-refresh LEIE"
                  class={[
                    "relative inline-flex h-6 w-11 items-center rounded-full transition-colors cursor-pointer",
                    if(@leie_config.auto_refresh, do: "bg-blue-700", else: "bg-gray-300")
                  ]}
                >
                  <span class={[
                    "inline-block h-4 w-4 transform rounded-full bg-white transition-transform",
                    if(@leie_config.auto_refresh, do: "translate-x-6", else: "translate-x-1")
                  ]} />
                </button>
                <span class="ml-2 text-xs text-gray-800">
                  {if @leie_config.auto_refresh, do: "Enabled", else: "Disabled"}
                </span>
              </div>
            </div>

            <div>
              <label for="leie-interval" class="block text-sm font-medium text-gray-900 mb-2">
                Refresh Interval
              </label>
              <select
                id="leie-interval"
                name="leie[interval_seconds]"
                class="w-full px-3 py-2 border border-gray-500 rounded-md text-sm text-gray-900 bg-white"
              >
                <option value="604800" selected={@leie_config.interval_seconds == 604_800}>
                  Weekly
                </option>
                <option value="2592000" selected={@leie_config.interval_seconds == 2_592_000}>
                  Monthly
                </option>
              </select>
              <p class="text-[10px] text-gray-800 mt-1">OIG updates the list once a month.</p>
            </div>

            <div>
              <label for="leie-url" class="block text-sm font-medium text-gray-900 mb-2">
                Download URL
              </label>
              <input
                id="leie-url"
                name="leie[download_url]"
                value={@leie_config.download_url}
                class="w-full px-3 py-2 border border-gray-500 rounded-md text-sm text-gray-900 bg-white"
                placeholder="https://oig.hhs.gov/exclusions/downloadables/UPDATED.csv"
              />
              <p class="text-[10px] text-gray-800 mt-1">
                OIG's full current list; it keeps the same URL each month.
              </p>
            </div>
          </div>

          <div :if={@leie_form_error} class="p-2 bg-red-100 border border-red-300 rounded">
            <p class="text-xs text-red-900">{@leie_form_error}</p>
          </div>

          <button
            type="submit"
            class="px-4 py-2 bg-blue-700 hover:bg-blue-800 text-white rounded-md text-sm font-medium cursor-pointer"
          >
            Save Settings
          </button>
        </.form>
      </div>
    </section>
    """
  end

  ## Helpers

  defp record_settings(socket, attrs) do
    details = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
    Audit.record(socket.assigns.current_user, "leie.settings_changed", details: details)
  end

  defp safe_get_config do
    Leie.get_refresh_config()
  rescue
    _ ->
      %{
        last_status: "never",
        last_refresh_at: nil,
        last_error: nil,
        auto_refresh: true,
        interval_seconds: 2_592_000,
        download_url: ""
      }
  end

  defp safe_get_status do
    Leie.get_status()
  catch
    :exit, _ -> %{refreshing: false}
  end

  defp safe_count(fun) do
    fun.()
  rescue
    _ -> 0
  end
end
