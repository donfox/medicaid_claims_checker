defmodule MedicaidClaimsCheckerWeb.FetchSourceLive.Index do
  use MedicaidClaimsCheckerWeb, :live_view

  alias MedicaidClaimsChecker.{Accounts, Audit}
  alias MedicaidClaimsChecker.Claims
  alias MedicaidClaimsChecker.Claims.{Evaluator, Fingerprint, JsonClaim}
  alias MedicaidClaimsChecker.Ingestion
  alias MedicaidClaimsChecker.Ingestion.ZipLimit
  alias MedicaidClaimsChecker.Nppes
  alias MedicaidClaimsCheckerWeb.AdminLive.NppesPanel
  alias MedicaidClaimsChecker.X12.FileClaims

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(MedicaidClaimsChecker.PubSub, Nppes.topic())
      Phoenix.PubSub.subscribe(MedicaidClaimsChecker.PubSub, Evaluator.topic())
    end

    {:ok,
     socket
     |> assign(:sources, Ingestion.list_fetch_sources())
     |> assign(:show_source_form, false)
     |> assign(:editing_source, nil)
     |> assign(:form_error, nil)
     |> assign(:source_name, "")
     |> assign(:source_uri, "")
     |> assign(:source_type, "sftp")
     |> assign(:expanded_source_ids, MapSet.new())
     |> assign(:adding_schedule_for, nil)
     |> assign(:editing_schedule, nil)
     |> assign(:schedule_cron, "")
     |> assign(:schedule_interval, "")
     |> assign(:source_password, "")
     |> assign(:source_username, "")
     |> assign(:nppes_summary, NppesPanel.summary())
     |> assign(:show_all_history, false)
     |> assign(:history_page, 1)
     |> assign(:history_from, "")
     |> assign(:history_to, "")
     |> load_batch_history()
     |> assign(:show_batch_history, false)
     |> assign(:expanded_batch_ids, MapSet.new())
     # Claims of expanded batches only: batch id => %{files: [...], total: n}
     |> assign(:batch_files, %{})
     |> assign(:expanded_batch_file_ids, MapSet.new())
     |> assign(:batch_risk_filter, nil)
     |> assign(:upload_status, :idle)
     |> assign(:upload_message, nil)
     |> assign(:pending_upload_batch_ids, MapSet.new())
     # Notes about the current upload (refused entries, translation issues,
     # duplicates), kept on the message after evaluation finishes.
     |> assign(:upload_notes, "")
     |> assign(:resubmission_available, Claims.test_resubmission_allowed?())
     |> assign(:allow_resubmission, Claims.test_resubmission_allowed?())
     |> allow_upload(:manual_files,
       accept: ~w(.json .x12 .edi .zip),
       max_entries: 100,
       max_file_size: 10_000_000,
       auto_upload: true
     )}
  end

  # --- NPPES: keep the read-only registry status line current ---

  @impl true
  def handle_info({:nppes_status, _payload}, socket) do
    {:noreply, assign(socket, :nppes_summary, NppesPanel.summary())}
  end

  def handle_info({:nppes_progress, _payload}, socket), do: {:noreply, socket}
  def handle_info({:nppes_config_updated, _config}, socket), do: {:noreply, socket}

  # --- Batch completion handlers ---

  def handle_info({:batch_completed, %{batch_id: batch_id} = payload}, socket) do
    socket = merge_batch_update(socket, batch_id)

    if MapSet.member?(socket.assigns.pending_upload_batch_ids, batch_id) do
      summary = Map.get(payload, :summary, %{})
      flagged = Map.get(summary, :flagged_for_review, 0)
      not_assessed = Map.get(summary, :not_assessed, 0)
      total = Map.get(summary, :total, 0)

      msg =
        cond do
          flagged > 0 ->
            "#{flagged}/#{total} claim(s) flagged for analyst review — see results below."
          not_assessed > 0 ->
            "Evaluation complete — see results below."
          total > 0 ->
            "#{total} claim(s) evaluated clean — see results below."
          true ->
            "Evaluation complete — see results below."
        end

      # A claim the engine could not check is never clean: say so on its own.
      msg =
        if not_assessed > 0 do
          msg <>
            " #{not_assessed}/#{total} claim(s) not assessed (the rules engine could not check them) — a BA must review them."
        else
          msg
        end

      {:noreply,
       socket
       |> assign(:upload_status, :done)
       |> assign(:upload_message, msg <> socket.assigns.upload_notes)
       |> assign(:show_batch_history, true)
       |> assign(:pending_upload_batch_ids, MapSet.delete(socket.assigns.pending_upload_batch_ids, batch_id))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:batch_completed, _payload}, socket) do
    {:noreply, socket}
  end

  def handle_info({:batch_failed, %{batch_id: batch_id} = payload}, socket) do
    socket = merge_batch_update(socket, batch_id)

    if MapSet.member?(socket.assigns.pending_upload_batch_ids, batch_id) do
      message =
        case Map.get(payload, :reason) do
          reason when is_binary(reason) and reason != "" -> "Evaluation failed: #{reason}"
          _ -> "Evaluation failed — see Jobs History for details."
        end

      {:noreply,
       socket
       |> assign(:upload_status, :error)
       |> assign(:upload_message, message <> socket.assigns.upload_notes)
       |> assign(:show_batch_history, true)
       |> assign(:pending_upload_batch_ids, MapSet.delete(socket.assigns.pending_upload_batch_ids, batch_id))}
    else
      {:noreply, merge_batch_update(socket, batch_id)}
    end
  end

  def handle_info({:batch_failed, _payload}, socket) do
    {:noreply, socket}
  end

  defp admin_event("toggle_add_source_form", _params, socket) do
    showing = !socket.assigns.show_source_form

    {:noreply,
     socket
     |> assign(:show_source_form, showing)
     |> assign(:editing_source, nil)
     |> assign(:form_error, nil)
     |> reset_source_form()}
  end

  defp admin_event("edit_source", %{"id" => id}, socket) do
    source = Ingestion.get_fetch_source!(id)

    {:noreply,
     socket
     |> assign(:show_source_form, true)
     |> assign(:editing_source, source)
     |> assign(:source_name, source.name)
     |> assign(:source_uri, source.uri)
     |> assign(:source_type, source.source_type)
     |> assign(:source_password, "")
     |> assign(:source_username, get_in(source.credentials, ["username"]) || "")
     |> assign(:form_error, nil)}
  end

  defp admin_event("save_source", %{"source" => params}, socket) do
    password = String.trim(params["password"] || "")
    username = String.trim(params["username"] || "")

    credentials =
      case socket.assigns.editing_source do
        nil -> %{}
        source -> source.credentials || %{}
      end

    credentials =
      credentials
      |> then(fn c -> if password != "", do: Map.put(c, "password", password), else: c end)
      |> then(fn c ->
        if username != "", do: Map.put(c, "username", username), else: Map.delete(c, "username")
      end)

    attrs = %{
      name: String.trim(params["name"] || ""),
      uri: String.trim(params["uri"] || ""),
      source_type: params["type"] || "sftp",
      credentials: credentials
    }

    result =
      case socket.assigns.editing_source do
        nil -> Ingestion.create_fetch_source(attrs)
        source -> Ingestion.update_fetch_source(source, attrs)
      end

    case result do
      {:ok, source} ->
        record_source_saved(socket, source, password != "")

        {:noreply,
         socket
         |> assign(:sources, Ingestion.list_fetch_sources())
         |> assign(:show_source_form, false)
         |> assign(:editing_source, nil)
         |> assign(:form_error, nil)
         |> reset_source_form()
         |> put_flash(
           :info,
           if(socket.assigns.editing_source, do: "Source updated.", else: "Source added.")
         )}

      {:error, changeset} ->
        message =
          changeset.errors
          |> Enum.map(fn {field, {error, _}} -> "#{field} #{error}" end)
          |> Enum.join(", ")

        {:noreply, assign(socket, :form_error, message)}
    end
  end

  defp admin_event("delete_source", %{"id" => id}, socket) do
    source = Ingestion.get_fetch_source!(id)

    case Ingestion.delete_fetch_source(source) do
      {:ok, _} ->
        Audit.record(socket.assigns.current_user, "fetch_source.deleted",
          target: {"fetch_source", source.id},
          details: %{"name" => source.name}
        )

        {:noreply,
         socket
         |> assign(:sources, Ingestion.list_fetch_sources())
         |> put_flash(:info, "Source deleted.")}

      {:error, _} ->
        {:noreply, assign(socket, :form_error, "Could not delete source.")}
    end
  end

  defp admin_event("toggle_source_enabled", %{"id" => id}, socket) do
    source = Ingestion.get_fetch_source!(id)
    {:ok, updated} = Ingestion.toggle_fetch_source_enabled(source)

    Audit.record(socket.assigns.current_user, "fetch_source.enabled_changed",
      target: {"fetch_source", source.id},
      details: %{"name" => source.name, "enabled" => updated.enabled}
    )

    {:noreply, assign(socket, :sources, Ingestion.list_fetch_sources())}
  end

  defp admin_event("toggle_expand_source", %{"id" => id}, socket) do
    case Integer.parse(id) do
      {parsed_id, ""} ->
        expanded = socket.assigns.expanded_source_ids

        updated =
          if MapSet.member?(expanded, parsed_id),
            do: MapSet.delete(expanded, parsed_id),
            else: MapSet.put(expanded, parsed_id)

        {:noreply, assign(socket, :expanded_source_ids, updated)}

      _ ->
        {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  # --- Schedule events ---

  defp admin_event("show_add_schedule", %{"source-id" => source_id}, socket) do
    case Integer.parse(source_id) do
      {parsed_id, ""} ->
        {:noreply,
         socket
         |> assign(:adding_schedule_for, parsed_id)
         |> assign(:editing_schedule, nil)
         |> assign(:schedule_cron, "")
         |> assign(:schedule_interval, "")}

      _ ->
        {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  defp admin_event("edit_schedule", %{"id" => id, "source-id" => source_id}, socket) do
    case Integer.parse(source_id) do
      {parsed_source_id, ""} ->
        schedule = Ingestion.get_fetch_schedule!(id)

        {:noreply,
         socket
         |> assign(:adding_schedule_for, parsed_source_id)
         |> assign(:editing_schedule, schedule)
         |> assign(:schedule_cron, schedule.cron_expression || "")
         |> assign(
           :schedule_interval,
           if(schedule.interval_seconds, do: to_string(schedule.interval_seconds), else: "")
         )}

      _ ->
        {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  defp admin_event("cancel_add_schedule", _params, socket) do
    {:noreply,
     socket
     |> assign(:adding_schedule_for, nil)
     |> assign(:editing_schedule, nil)}
  end

  defp admin_event("update_schedule_form", %{"schedule" => params}, socket) do
    {:noreply,
     socket
     |> assign(:schedule_cron, params["cron"] || "")
     |> assign(:schedule_interval, params["interval"] || "")}
  end

  defp admin_event("save_schedule", %{"schedule" => params}, socket) do
    source_id = socket.assigns.adding_schedule_for

    attrs =
      cond do
        String.trim(params["cron"] || "") != "" ->
          %{
            fetch_source_id: source_id,
            cron_expression: String.trim(params["cron"]),
            interval_seconds: nil
          }

        String.trim(params["interval"] || "") != "" ->
          case Integer.parse(params["interval"]) do
            {seconds, _} ->
              %{fetch_source_id: source_id, interval_seconds: seconds, cron_expression: nil}

            :error ->
              %{fetch_source_id: source_id}
          end

        true ->
          %{fetch_source_id: source_id}
      end

    result =
      case socket.assigns.editing_schedule do
        nil -> Ingestion.create_fetch_schedule(attrs)
        schedule -> Ingestion.update_fetch_schedule(schedule, attrs)
      end

    case result do
      {:ok, schedule} ->
        action = if socket.assigns.editing_schedule, do: "fetch_schedule.updated", else: "fetch_schedule.created"
        Audit.record(socket.assigns.current_user, action, target: {"fetch_schedule", schedule.id}, details: schedule_details(schedule))

        {:noreply,
         socket
         |> assign(:sources, Ingestion.list_fetch_sources())
         |> assign(:adding_schedule_for, nil)
         |> assign(:editing_schedule, nil)}

      {:error, changeset} ->
        message =
          changeset.errors
          |> Enum.map(fn {field, {error, _}} -> "#{field} #{error}" end)
          |> Enum.join(", ")

        {:noreply, assign(socket, :form_error, message)}
    end
  end

  defp admin_event("delete_schedule", %{"id" => id}, socket) do
    schedule = Ingestion.get_fetch_schedule!(id)
    {:ok, _} = Ingestion.delete_fetch_schedule(schedule)
    Audit.record(socket.assigns.current_user, "fetch_schedule.deleted", target: {"fetch_schedule", schedule.id}, details: schedule_details(schedule))
    {:noreply, assign(socket, :sources, Ingestion.list_fetch_sources())}
  end

  defp admin_event("toggle_schedule_enabled", %{"id" => id}, socket) do
    schedule = Ingestion.get_fetch_schedule!(id)
    {:ok, updated} = Ingestion.toggle_fetch_schedule_enabled(schedule)
    Audit.record(socket.assigns.current_user, "fetch_schedule.enabled_changed", target: {"fetch_schedule", schedule.id}, details: schedule_details(updated))
    {:noreply, assign(socket, :sources, Ingestion.list_fetch_sources())}
  end

  # --- Manual Upload event handlers ---

  # Fetch sources and schedules are managed by administrators only: a source
  # can point at any directory on the server or any address on the network.
  @admin_events ~w(toggle_add_source_form edit_source save_source delete_source
                   toggle_source_enabled toggle_expand_source show_add_schedule
                   edit_schedule cancel_add_schedule update_schedule_form
                   save_schedule delete_schedule toggle_schedule_enabled)

  @impl true
  def handle_event(event, params, socket) when event in @admin_events do
    if admin?(socket),
      do: admin_event(event, params, socket),
      else: {:noreply, put_flash(socket, :error, "Only an administrator can change fetch sources and schedules.")}
  end

  # Choosing new files replaces the previous upload's result.
  def handle_event("validate_manual_uploads", _params, socket) do
    {:noreply, dismiss_upload_result(socket)}
  end

  def handle_event("toggle_allow_resubmission", _params, socket) do
    {:noreply, assign(socket, :allow_resubmission, socket.assigns.resubmission_available and !socket.assigns.allow_resubmission)}
  end

  def handle_event("dismiss_upload_message", _params, socket) do
    {:noreply, dismiss_upload_result(socket)}
  end

  def handle_event("clear_manual_uploads", _params, socket) do
    socket =
      Enum.reduce(socket.assigns.uploads.manual_files.entries, socket, fn entry, acc_socket ->
        cancel_upload(acc_socket, :manual_files, entry.ref)
      end)

    {:noreply,
     socket
     |> assign(:upload_status, :idle)
     |> assign(:upload_message, nil)}
  end

  def handle_event("process_manual_upload", _params, socket) do
    socket = socket |> assign(:upload_message, nil) |> assign(:upload_notes, "")

    files =
      consume_uploaded_entries(socket, :manual_files, fn %{path: path}, entry ->
        content = File.read!(path)
        {:ok, {entry.client_name, content}}
      end)

    if files == [] do
      {:noreply,
       socket
       |> assign(:upload_status, :error)
       |> assign(:upload_message, "No valid files to process.")}
    else
      # Split files by extension
      {json_files, x12_files, zip_files} = classify_files(files)

      # Extract zip files and classify their contents
      {zip_json, zip_x12, zip_refused} = extract_and_classify_zips(zip_files)
      json_files = json_files ++ zip_json
      x12_files = x12_files ++ zip_x12

      zip_note =
        if zip_refused == [], do: "", else: " Not unpacked: " <> Enum.join(zip_refused, " | ") <> "."

      if json_files == [] and x12_files == [] do
        {:noreply,
         socket
         |> assign(:upload_status, :error)
         |> assign(
           :upload_message,
           "No processable claims found. Supported file types: .json, .x12, .edi, .zip" <> zip_note
         )}
      else
        socket = socket |> assign(:upload_status, :processing) |> add_upload_notes(zip_note)

        # Process JSON files directly through batch ingestion
        socket = process_json_files(socket, json_files)

        # Translate X12/EDI files in-process and ingest them locally
        socket = process_x12_files(socket, x12_files)

        {:noreply, update(socket, :upload_message, &((&1 || "") <> zip_note))}
      end
    end
  end

  # --- Jobs History event handlers ---

  def handle_event("toggle_batch_history", _params, socket) do
    {:noreply, assign(socket, :show_batch_history, !socket.assigns.show_batch_history)}
  end

  def handle_event("toggle_batch_detail", %{"id" => id}, socket) do
    case Integer.parse(id) do
      {parsed_id, ""} ->
        expanded = socket.assigns.expanded_batch_ids

        if MapSet.member?(expanded, parsed_id) do
          {:noreply,
           socket
           |> assign(:expanded_batch_ids, MapSet.delete(expanded, parsed_id))
           |> assign(:batch_files, Map.delete(socket.assigns.batch_files, parsed_id))}
        else
          {:noreply,
           socket
           |> assign(:expanded_batch_ids, MapSet.put(expanded, parsed_id))
           |> load_batch_files(parsed_id)}
        end

      _ ->
        {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  def handle_event("toggle_batch_file_detail", %{"id" => id}, socket) do
    case Integer.parse(id) do
      {parsed_id, ""} ->
        expanded = socket.assigns.expanded_batch_file_ids

        updated =
          if MapSet.member?(expanded, parsed_id),
            do: MapSet.delete(expanded, parsed_id),
            else: MapSet.put(expanded, parsed_id)

        {:noreply, assign(socket, :expanded_batch_file_ids, updated)}

      _ ->
        {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  def handle_event("filter_batch_risk", %{"level" => level}, socket) do
    current = socket.assigns.batch_risk_filter
    new_filter = if current == level, do: nil, else: level
    {:noreply, socket |> assign(:batch_risk_filter, new_filter) |> reload_expanded_batch_files()}
  end

  def handle_event("refresh_batch_history", _params, socket) do
    {:noreply,
     socket
     |> load_batch_history()
     |> put_flash(:info, "Batch history refreshed")}
  end

  # Clearing the display only records a per-user cutoff time; batches and
  # claims stay in the database and remain reachable via "Show all".
  def handle_event("clear_history_display", _params, socket) do
    case socket.assigns.current_user do
      nil ->
        {:noreply, put_flash(socket, :error, "You must be signed in to clear the display.")}

      user ->
        {:ok, user} = Accounts.set_history_cleared_at(user, DateTime.utc_now(:second))

        {:noreply,
         socket
         |> assign(:current_user, user)
         |> assign(:show_all_history, false)
         |> assign(:history_page, 1)
         |> assign(:expanded_batch_ids, MapSet.new())
         |> assign(:batch_files, %{})
         |> load_batch_history()
         |> dismiss_upload_result()
         |> put_flash(:info, "Display cleared. All records are kept — use \"Show all\" to see them.")}
    end
  end

  def handle_event("toggle_show_all_history", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_all_history, !socket.assigns.show_all_history)
     |> assign(:history_page, 1)
     |> load_batch_history()}
  end

  def handle_event("history_page", %{"page" => page}, socket) do
    case Integer.parse(page) do
      {n, ""} when n >= 1 ->
        {:noreply, socket |> assign(:history_page, n) |> load_batch_history()}

      _ ->
        {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  def handle_event("filter_history_dates", params, socket) do
    {:noreply,
     socket
     |> assign(:history_from, Map.get(params, "from", ""))
     |> assign(:history_to, Map.get(params, "to", ""))
     |> assign(:history_page, 1)
     |> load_batch_history()}
  end

  def handle_event("reset_history_dates", _params, socket) do
    {:noreply,
     socket
     |> assign(:history_from, "")
     |> assign(:history_to, "")
     |> assign(:history_page, 1)
     |> load_batch_history()}
  end

  def handle_event("dismiss_batch", %{"id" => id}, socket) do
    case Integer.parse(id) do
      {batch_id, ""} ->
        {:noreply,
         socket
         |> assign(:batch_history, Enum.reject(socket.assigns.batch_history, &(&1.id == batch_id)))
         |> assign(:expanded_batch_ids, MapSet.delete(socket.assigns.expanded_batch_ids, batch_id))
         |> assign(:batch_files, Map.delete(socket.assigns.batch_files, batch_id))}

      _ ->
        {:noreply, put_flash(socket, :error, "Invalid request.")}
    end
  end

  defp classify_files(files) do
    Enum.reduce(files, {[], [], []}, fn {filename, content}, {json, x12, zip} ->
      ext = filename |> Path.extname() |> String.downcase()

      case ext do
        ".json" -> {[{filename, content} | json], x12, zip}
        ".x12" -> {json, [{filename, content} | x12], zip}
        ".edi" -> {json, [{filename, content} | x12], zip}
        ".zip" -> {json, x12, [{filename, content} | zip]}
        _ -> {json, x12, zip}
      end
    end)
  end

  # {json_files, x12_files, refused}: refused names each zip not unpacked
  # because it would unpack too large (see Ingestion.ZipLimit).
  defp extract_and_classify_zips(zip_files) do
    zip_files
    |> Enum.reduce({[], [], []}, fn {zip_name, content}, {json_acc, x12_acc, refused} ->
      case ZipLimit.check(content) do
        :ok ->
          {json, x12} = unzip_and_classify(content, {json_acc, x12_acc})
          {json, x12, refused}

        {:error, "it is not" <> _} ->
          # A corrupt zip: nothing to unpack, as before.
          {json_acc, x12_acc, refused}

        {:error, reason} ->
          {json_acc, x12_acc, refused ++ ["#{zip_name}: #{reason}"]}
      end
    end)
  end

  defp unzip_and_classify(content, {json_acc, x12_acc}) do
      case :zip.unzip(content, [:memory]) do
        {:ok, entries} ->
          Enum.reduce(entries, {json_acc, x12_acc}, fn {name, data}, {j, x} ->
            filename = to_string(name)

            case Path.safe_relative(filename) do
              {:ok, safe_name} ->
                ext = safe_name |> Path.extname() |> String.downcase()

                case ext do
                  ".json" -> {[{safe_name, data} | j], x}
                  ".x12" -> {j, [{safe_name, data} | x]}
                  ".edi" -> {j, [{safe_name, data} | x]}
                  _ -> {j, x}
                end

              :error ->
                require Logger
                Logger.warning("ZIP entry rejected (path traversal): #{inspect(filename)}")
                {j, x}
            end
          end)

        {:error, _} ->
          {json_acc, x12_acc}
      end
  end

  # Counts only: file names and claim contents can name members.
  defp record_upload(socket, batch, format, edi_files, duplicates) do
    Audit.record(socket.assigns.current_user, "claims.uploaded",
      target: {"batch", batch.batch_id},
      details: %{"format" => format, "claims" => length(edi_files), "duplicates_refused" => length(duplicates)}
    )
  end

  # The address can't hold a password (FetchSource refuses one); the
  # password itself is never recorded, only that it was changed.
  defp record_source_saved(socket, source, password_changed?) do
    action = if socket.assigns.editing_source, do: "fetch_source.updated", else: "fetch_source.created"

    Audit.record(socket.assigns.current_user, action,
      target: {"fetch_source", source.id},
      details: %{
        "name" => source.name,
        "uri" => source.uri,
        "source_type" => source.source_type,
        "password_changed" => password_changed?
      }
    )
  end

  defp schedule_details(schedule) do
    %{
      "fetch_source_id" => schedule.fetch_source_id,
      "cron_expression" => schedule.cron_expression,
      "interval_seconds" => schedule.interval_seconds,
      "enabled" => schedule.enabled
    }
  end

  defp process_json_files(socket, []), do: socket

  defp process_json_files(socket, json_files) do
    batch_id = Ecto.UUID.generate()

    timestamp =
      DateTime.utc_now()
      |> DateTime.shift_zone!("America/New_York")
      |> Calendar.strftime("%b %d, %Y %I:%M %p %Z")

    {claims, refused} =
      Enum.reduce(json_files, {[], []}, fn {filename, content}, {claims_acc, refused_acc} ->
        case JsonClaim.parse(content) do
          {:ok, file_claims, file_refused} ->
            entries = filename |> json_claim_entries(file_claims) |> with_source_file(filename, content)
            refused = Enum.map(file_refused, fn {pos, reason} -> "#{filename} (entry #{pos}): #{reason}" end)
            {Enum.reverse(entries) ++ claims_acc, Enum.reverse(refused) ++ refused_acc}

          {:error, reason} ->
            {claims_acc, ["#{filename}: #{reason}" | refused_acc]}
        end
      end)

    claims = Enum.reverse(claims)
    refused_suffix = format_refused_json(Enum.reverse(refused))

    if claims != [] do
      params = %{
        "batch_id" => batch_id,
        "batch_name" => "Manual Upload - #{timestamp}",
        "source" => "manual_upload",
        "claims" => claims,
        "allow_resubmission" => socket.assigns.allow_resubmission,
        "uploaded_by_id" => socket.assigns.current_user && socket.assigns.current_user.id
      }

      case Claims.ingest_batch(params) do
        {:ok, %{edi_files: [], duplicates: duplicates}} ->
          refused_duplicates(socket, "Nothing was evaluated: every claim was already submitted.#{refused_suffix}", duplicates)

        {:ok, %{batch: batch, edi_files: edi_files, duplicates: duplicates}} ->
          record_upload(socket, batch, "json", edi_files, duplicates)

          socket
          |> assign(:upload_status, :processing)
          |> assign(
            :upload_message,
            "#{length(edi_files)} JSON claim(s) submitted for evaluation — evaluating...#{refused_suffix}#{duplicates_suffix(duplicates)}"
          )
          |> add_upload_notes(refused_suffix <> duplicates_suffix(duplicates))
          |> show_newest_history()
          |> assign(:pending_upload_batch_ids, MapSet.put(socket.assigns.pending_upload_batch_ids, batch.batch_id))

        {:error, reason} ->
          socket
          |> assign(:upload_status, :error)
          |> assign(
            :upload_message,
            (socket.assigns.upload_message || "") <>
              " JSON ingestion error: #{inspect(reason)}"
          )
      end
    else
      socket
      |> assign(:upload_status, :error)
      |> assign(
        :upload_message,
        String.trim(
          (socket.assigns.upload_message || "") <>
            " No claims found in the uploaded JSON files.#{refused_suffix}"
        )
      )
    end
  end

  # One claim keeps the file's name; claims from a multi-claim file are named
  # like split X12 claims (<file>_<claim_id>.json), by position if no claim_id.
  defp json_claim_entries(filename, [claim]), do: [%{"filename" => filename, "claim" => claim}]

  defp json_claim_entries(filename, claims) do
    claims
    |> Enum.with_index(1)
    |> Enum.map(fn {claim, pos} ->
      %{"filename" => to_split_filename(filename, claim["claim_id"] || pos), "claim" => claim}
    end)
  end

  # Every claim in the upload was already submitted: nothing is evaluated.
  # The refused batch is still recorded and shows in history.
  defp refused_duplicates(socket, message, duplicates) do
    socket
    |> assign(:upload_status, :error)
    |> assign(:upload_message, "#{message}#{duplicates_suffix(duplicates)}")
    |> show_newest_history()
  end

  # Clears a finished upload's message; an upload still in progress keeps its own.
  defp dismiss_upload_result(socket) do
    if socket.assigns.upload_status in [:done, :error] do
      socket |> assign(:upload_status, :idle) |> assign(:upload_message, nil)
    else
      socket
    end
  end

  defp add_upload_notes(socket, notes), do: assign(socket, :upload_notes, socket.assigns.upload_notes <> notes)

  defp duplicates_suffix([]), do: ""
  defp duplicates_suffix(duplicates), do: " " <> Claims.duplicates_notice(duplicates)

  # Tags each claim with the file it came from, so ingest can refuse a file
  # that was already submitted.
  defp with_source_file(entries, filename, content) do
    source = %{"filename" => filename, "sha256" => Fingerprint.file(content)}
    Enum.map(entries, &Map.put(&1, "source_file", source))
  end

  defp format_refused_json([]), do: ""

  defp format_refused_json(refused) do
    shown = refused |> Enum.take(3) |> Enum.join(" | ")
    more_count = max(length(refused) - 3, 0)
    more_text = if more_count > 0, do: " (and #{more_count} more)", else: ""
    " Not accepted: #{shown}#{more_text}"
  end

  defp process_x12_files(socket, []), do: socket

  defp process_x12_files(socket, x12_files) do
    batch_id = Ecto.UUID.generate()

    timestamp =
      DateTime.utc_now()
      |> DateTime.shift_zone!("America/New_York")
      |> Calendar.strftime("%b %d, %Y %I:%M %p %Z")

    {claims, failures} =
      Enum.reduce(x12_files, {[], []}, fn file, {claims_acc, failures_acc} ->
        {file_claims, file_failures} = translate_x12_file(file)
        {claims_acc ++ file_claims, failures_acc ++ file_failures}
      end)

    prior = socket.assigns.upload_message
    failure_suffix = format_translation_failures(failures)

    if claims == [] do
      base = "X12/EDI translation produced no claims."

      socket
      |> assign(:upload_status, :error)
      |> assign(
        :upload_message,
        if(prior,
          do: "#{prior} #{base}#{failure_suffix}",
          else: "#{base}#{failure_suffix}"
        )
      )
    else
      params = %{
        "batch_id" => batch_id,
        "batch_name" => "Manual Upload - #{timestamp}",
        "source" => "manual_upload",
        "claims" => claims,
        "allow_resubmission" => socket.assigns.allow_resubmission,
        "uploaded_by_id" => socket.assigns.current_user && socket.assigns.current_user.id
      }

      case Claims.ingest_batch(params) do
        {:ok, %{edi_files: [], duplicates: duplicates}} ->
          base = "Nothing was evaluated: every claim was already submitted.#{failure_suffix}"
          refused_duplicates(socket, if(prior, do: "#{prior} #{base}", else: base), duplicates)

        {:ok, %{batch: batch, edi_files: edi_files, duplicates: duplicates}} ->
          record_upload(socket, batch, "x12", edi_files, duplicates)
          base = "#{length(edi_files)} X12/EDI claim(s) translated — evaluating..."
          message = "#{base}#{failure_suffix}#{duplicates_suffix(duplicates)}"

          socket
          |> assign(:upload_status, :processing)
          |> assign(:upload_message, if(prior, do: "#{prior} #{message}", else: message))
          |> add_upload_notes(failure_suffix <> duplicates_suffix(duplicates))
          |> show_newest_history()
          |> assign(:pending_upload_batch_ids, MapSet.put(socket.assigns.pending_upload_batch_ids, batch.batch_id))

        {:error, reason} ->
          socket
          |> assign(:upload_status, :error)
          |> assign(
            :upload_message,
            if(prior,
              do: "#{prior} X12/EDI ingestion error: #{inspect(reason)}",
              else: "X12/EDI ingestion error: #{inspect(reason)}"
            )
          )
      end
    end
  end

  # Claims from one X12/EDI file, and its problems as message text.
  defp translate_x12_file({filename, content}) do
    {claims, problems} = FileClaims.claims(filename, content)
    {claims, Enum.map(problems, &"#{&1["filename"]}: #{&1["reason"]}")}
  end

  defp format_translation_failures([]), do: ""

  defp format_translation_failures(failures) do
    shown = failures |> Enum.take(3) |> Enum.join(" | ")
    more_count = max(length(failures) - 3, 0)

    more_text =
      if more_count > 0 do
        " (and #{more_count} more)"
      else
        ""
      end

    " Translation issues: #{shown}#{more_text}"
  end

  defp to_split_filename(filename, claim_id) do
    "#{Path.rootname(filename)}_#{claim_id}.json"
  end

  defp reset_source_form(socket) do
    socket
    |> assign(:source_name, "")
    |> assign(:source_uri, "")
    |> assign(:source_type, "sftp")
    |> assign(:source_password, "")
    |> assign(:source_username, "")
  end

  defp schedule_description(schedule) do
    cond do
      schedule.cron_expression -> "Cron: #{schedule.cron_expression}"
      schedule.interval_seconds -> "Every #{humanize_interval(schedule.interval_seconds)}"
      true -> "No schedule"
    end
  end

  defp humanize_interval(seconds) when seconds < 3600, do: "#{div(seconds, 60)} min"
  defp humanize_interval(seconds) when seconds < 86400, do: "#{div(seconds, 3600)} hr"
  defp humanize_interval(seconds), do: "#{div(seconds, 86400)} day"

  defp source_type_label("sftp"), do: "SFTP"
  defp source_type_label("local"), do: "Local"
  defp source_type_label("http"), do: "HTTP"
  defp source_type_label(other), do: other

  # --- Jobs History helpers ---

  @history_per_page 20
  @history_tz "America/New_York"

  defp load_batch_history(socket) do
    a = socket.assigns
    date_opts = history_date_opts(a.history_from, a.history_to)
    cleared_at = a.current_user && a.current_user.history_cleared_at

    cutoff_opts =
      if cleared_at && !a.show_all_history, do: [inserted_after: cleared_at], else: []

    {batches, total} =
      Claims.list_batches_page(
        date_opts ++ cutoff_opts ++ [page: a.history_page, per_page: @history_per_page]
      )

    # How many matching batches the user's "clear" is currently hiding.
    hidden =
      if cutoff_opts == [] do
        0
      else
        Claims.count_batches(date_opts) - total
      end

    total_pages = max(div(total + @history_per_page - 1, @history_per_page), 1)

    if a.history_page > total_pages do
      socket |> assign(:history_page, total_pages) |> load_batch_history()
    else
      socket
      |> assign(:batch_history, Enum.map(batches, &build_batch_entry/1))
      |> assign(:history_total, total)
      |> assign(:history_total_pages, total_pages)
      |> assign(:history_hidden_count, hidden)
      |> reload_expanded_batch_files()
    end
  end

  # Timestamps are stored in UTC; show them in the same zone as batch names
  # and the date filter, so one upload never appears under two dates.
  defp local_time(%DateTime{} = dt) do
    dt |> DateTime.shift_zone!(@history_tz) |> Calendar.strftime("%b %d, %Y %I:%M %p %Z")
  end

  defp local_time(_), do: ""

  defp pluralize(1, singular, _plural), do: "1 #{singular}"
  defp pluralize(n, _singular, plural), do: "#{n} #{plural}"

  # Dates are entered in the app's display time zone; "to" is inclusive.
  defp history_date_opts(from, to) do
    from_opt =
      case Date.from_iso8601(from || "") do
        {:ok, d} -> [from: local_to_utc(d, ~T[00:00:00])]
        _ -> []
      end

    to_opt =
      case Date.from_iso8601(to || "") do
        {:ok, d} -> [to: local_to_utc(d, ~T[23:59:59])]
        _ -> []
      end

    from_opt ++ to_opt
  end

  defp local_to_utc(date, time) do
    case DateTime.new(date, time, @history_tz) do
      {:ok, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
      {:ambiguous, dt, _} -> DateTime.shift_zone!(dt, "Etc/UTC")
      {:gap, _, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
    end
  end

  # After an upload, jump to the first unfiltered page so the new batch is visible.
  defp show_newest_history(socket) do
    socket
    |> assign(:history_page, 1)
    |> assign(:history_from, "")
    |> assign(:history_to, "")
    |> load_batch_history()
  end

  # Checked against the database, not the user as loaded when the page opened.
  defp admin?(socket) do
    match?(
      %{active: true, is_admin: true},
      socket.assigns[:current_user] && Accounts.get_user(socket.assigns.current_user.id)
    )
  end

  # A batch row in Jobs History. Its claims are loaded only while the batch
  # is expanded (load_batch_files/2): a page of large batches would
  # otherwise hold every claim of every batch in this page's process.
  defp build_batch_entry(batch) do
    %{
      id: batch.id,
      batch_id: batch.batch_id,
      batch_name: batch.batch_name,
      source: batch.source,
      uploaded_by: uploader_email(batch),
      status: batch.status,
      file_count: batch.file_count,
      duplicates: batch.duplicates || [],
      rejected_files: batch.rejected_files || [],
      inserted_at: batch.inserted_at,
      completed_at: batch.completed_at
    }
  end

  defp uploader_email(%{uploaded_by: %{email: email}}), do: email
  defp uploader_email(_), do: nil

  @batch_files_limit 500

  # The expanded batch's claims under the current risk filter: at most
  # @batch_files_limit, flagged first, with the number that match.
  defp load_batch_files(socket, batch_id) do
    {files, total} =
      Claims.list_batch_claims(batch_id, socket.assigns.batch_risk_filter, @batch_files_limit)

    entry = %{files: Enum.map(files, &file_entry/1), total: total}
    assign(socket, :batch_files, Map.put(socket.assigns.batch_files, batch_id, entry))
  end

  defp reload_expanded_batch_files(socket) do
    on_page = MapSet.new(socket.assigns.batch_history, & &1.id)

    # Mount loads the history before any batch is expanded.
    socket.assigns
    |> Map.get(:expanded_batch_ids, MapSet.new())
    |> Enum.filter(&MapSet.member?(on_page, &1))
    |> Enum.reduce(assign(socket, :batch_files, %{}), &load_batch_files(&2, &1))
  end

  defp file_entry(f) do
    report = f.evaluation_report || %{}

    matched_results =
      (report["results"] || [])
      |> Enum.filter(& &1["resultMatched"])
      |> Enum.map(fn r ->
        %{
          rule: r["resultRuleName"],
          detail: r["resultDetails"],
          action: action_label(r["resultAction"])
        }
      end)

    %{
      id: f.id,
      filename: normalize_filename(f.filename),
      status: f.status,
      not_assessed: f.status == "not_assessed",
      error: f.error_message,
      risk: report["overallRisk"] || if(f.status == "not_assessed", do: "Not assessed", else: "N/A"),
      matched_rules: report["matchedRules"] || 0,
      weighted_score: report["weightedScore"] || 0,
      matched_results: matched_results,
      not_checked: not_checked_rules(report)
    }
  end

  defp merge_batch_update(socket, batch_id) do
    case Claims.get_batch_by_batch_id(batch_id) do
      nil ->
        socket

      batch ->
        updated = build_batch_entry(batch)
        history = socket.assigns.batch_history

        if Enum.any?(history, &(&1.batch_id == batch_id)) do
          new_history = Enum.map(history, fn b -> if b.batch_id == batch_id, do: updated, else: b end)
          socket = assign(socket, :batch_history, new_history)

          if MapSet.member?(socket.assigns.expanded_batch_ids, batch.id),
            do: load_batch_files(socket, batch.id),
            else: socket
        else
          # A batch not on screen yet: reload so paging, filters and counts stay right.
          load_batch_history(socket)
        end
    end
  end

  defp file_type_color(filename) do
    case filename |> Path.extname() |> String.downcase() do
      ".json" -> "bg-green-500"
      ".x12" -> "bg-purple-500"
      ".edi" -> "bg-purple-500"
      ".zip" -> "bg-orange-500"
      _ -> "bg-gray-500"
    end
  end

  defp file_type_badge(filename) do
    case filename |> Path.extname() |> String.downcase() do
      ".json" -> "bg-green-100 text-green-900"
      ".x12" -> "bg-purple-100 text-purple-800"
      ".edi" -> "bg-purple-100 text-purple-800"
      ".zip" -> "bg-orange-100 text-orange-800"
      _ -> "bg-gray-100 text-gray-800"
    end
  end

  defp file_type_label(filename) do
    case filename |> Path.extname() |> String.downcase() do
      ".json" -> "JSON"
      ".x12" -> "X12"
      ".edi" -> "EDI"
      ".zip" -> "ZIP"
      ext -> ext
    end
  end

  defp normalize_filename(filename) do
    case Path.extname(filename) do
      ext when ext in [".x12", ".edi", ".X12", ".EDI"] ->
        Path.rootname(filename) <> ".json"

      "" ->
        filename <> ".json"

      _ ->
        filename
    end
  end

  defp upload_error_to_string(:too_large), do: "File is too large (max 10 MB)."

  defp upload_error_to_string(:not_accepted),
    do: "File type not accepted. Allowed: .json, .x12, .edi, .zip"

  defp upload_error_to_string(:too_many_files), do: "Too many files selected (max 100)."
  defp upload_error_to_string(err), do: "Upload error: #{inspect(err)}"

  defp action_label(%{"tag" => "RejectClaim'"}), do: "REJECT"
  defp action_label(%{"tag" => "FlagFraud'"}), do: "FRAUD"
  defp action_label(%{"tag" => "RequireReview'"}), do: "REVIEW"
  defp action_label(%{"tag" => "CompositeAction'", "contents" => [first | _]}),
    do: action_label(first)
  defp action_label(_), do: "UNKNOWN"

  # Rules the engine could not decide because data they need is missing or
  # unusable. Reports stored before the engine reported this have none.
  # `missing` is what the engine named, e.g. "financial.claim_amount missing";
  # nil for reports stored before the engine named fields.
  defp not_checked_rules(report) do
    (report["results"] || [])
    |> Enum.filter(& &1["resultUndecided"])
    |> Enum.map(&%{rule: &1["resultRuleName"], missing: missing_fields(&1["resultDetails"])})
  end

  # The engine writes "Rule did not match: missing or unusable data (<reasons>)".
  defp missing_fields(details) when is_binary(details) do
    case Regex.run(~r/missing or unusable data \((.+)\)\z/s, details) do
      [_, reasons] -> reasons
      _ -> nil
    end
  end

  defp missing_fields(_), do: nil
end
