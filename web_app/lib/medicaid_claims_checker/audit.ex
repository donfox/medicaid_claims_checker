defmodule MedicaidClaimsChecker.Audit do
  @moduledoc """
  The audit log: who logged in, who changed a rule, what an admin changed,
  who uploaded claims. HIPAA's Security Rule requires a record of access to
  systems holding patient data (docs/CLAIM_REVIEW.md, "Logging and audit").

  Rows are only ever added; the database refuses changes and deletions.

  `details` must never hold member or claim contents, file names (they can
  name members), passwords, tokens or fetch-source credentials. Record
  names, IDs, counts and settings only.

  Recording happens after the action succeeds. If the row cannot be written,
  the error is logged and the action stands: an audit failure doesn't undo
  a user's change.

  Claim views, member-detail reveals, BA decisions and sign-offs are
  recorded by the claim page; queue takes and releases, claim reports and
  decisions exports by their pages (see "BA claim review" in
  docs/CLAIM_REVIEW.md). Picking a claim for the random audit sample is
  not an action by a user: the claim's `audit_sampled_at` records it.
  """

  import Ecto.Query
  require Logger

  alias MedicaidClaimsChecker.Accounts.User
  alias MedicaidClaimsChecker.Audit.Event
  alias MedicaidClaimsChecker.Repo

  # Every action the log accepts, with the words the Admin page shows.
  @actions %{
    # Accounts
    "user.logged_in" => "Logged in",
    "user.login_failed" => "Login failed",
    "user.logged_out" => "Logged out",
    "user.registered" => "Registered",
    "user.password_set" => "Set password from a link",
    "user.password_changed" => "Changed password",
    "user.email_changed" => "Changed email",
    "user.profile_changed" => "Changed name or username",
    "user.other_sessions_logged_out" => "Logged out other sessions",
    # Admin: users and registration
    "admin.registration_changed" => "Opened or closed registration",
    "admin.user_active_changed" => "Activated or deactivated a user",
    "admin.user_admin_changed" => "Granted or removed admin rights",
    "admin.password_link_created" => "Created a password link",
    "admin.audit_sample_changed" => "Changed the random audit sample",
    # Admin: reference data
    "nppes.refresh_started" => "Started an NPPES refresh",
    "nppes.refresh_cancelled" => "Cancelled an NPPES refresh",
    "nppes.settings_changed" => "Changed NPPES settings",
    "leie.refresh_started" => "Started an LEIE refresh",
    "leie.settings_changed" => "Changed LEIE settings",
    # Admin: fetch sources
    "fetch_source.created" => "Added a fetch source",
    "fetch_source.updated" => "Changed a fetch source",
    "fetch_source.deleted" => "Deleted a fetch source",
    "fetch_source.enabled_changed" => "Switched a fetch source on or off",
    "fetch_schedule.created" => "Added a fetch schedule",
    "fetch_schedule.updated" => "Changed a fetch schedule",
    "fetch_schedule.deleted" => "Deleted a fetch schedule",
    "fetch_schedule.enabled_changed" => "Switched a fetch schedule on or off",
    # Business Rules
    "rule.created" => "Added a rule",
    "rule.updated" => "Changed a rule",
    "rule.status_changed" => "Switched a rule on or off",
    "rule.deleted" => "Removed a rule",
    # Claims Intake
    "claims.uploaded" => "Uploaded claims",

    "claim.viewed" => "Viewed a claim",
    "claim.member_revealed" => "Revealed a claim's member details",
    "claim.original_shown" => "Showed a claim's original (member details)",
    "claim.report_viewed" => "Opened a claim's report",
    "claim.decision_recorded" => "Recorded a decision on a claim",
    "claim.referral_signed_off" => "Signed off a referral",
    "claim.referral_returned" => "Returned a referral",
    "claim.reopen_requested" => "Asked to reopen a final review",
    "claim.reopen_approved" => "Approved reopening a review",
    "claim.reopen_refused" => "Refused reopening a review",
    "claim.assigned" => "Took a claim from the review queue",
    "claim.released" => "Released a claim back to the review queue",
    "reviews.exported" => "Exported the decisions report (CSV)"
  }
  @action_names Map.keys(@actions)

  @doc "Every action the log accepts."
  def actions, do: @action_names

  @doc "The words shown for an action."
  def action_label(action), do: Map.get(@actions, action, action)

  @doc """
  Records one action by `actor` (a `%User{}`, a user ID or nil).

  Options:
    * `:target` - `{type, id}` of what the action was done to, e.g. `{"user", 42}`
    * `:details` - a small map of names, IDs and settings (see the moduledoc)
    * `:ip` - the browser's address, as a tuple or string

  Raises for an action not in `actions/0`: that is a programming error.
  Returns `{:ok, event}`, or `{:error, reason}` after logging it.
  """
  def record(actor, action, opts \\ []) do
    unless action in @action_names do
      raise ArgumentError, "unknown audit action: #{inspect(action)}"
    end

    {target_type, target_id} =
      case Keyword.get(opts, :target) do
        {type, id} -> {to_string(type), to_string(id)}
        nil -> {nil, nil}
      end

    attrs = %{
      user_id: user_id(actor),
      action: action,
      target_type: target_type,
      target_id: target_id,
      details: Keyword.get(opts, :details, %{}),
      ip: format_ip(Keyword.get(opts, :ip))
    }

    try do
      case %Event{} |> Event.changeset(attrs, @action_names) |> Repo.insert() do
        {:ok, event} ->
          {:ok, event}

        {:error, changeset} ->
          Logger.error("Audit event #{action} not recorded: #{inspect(changeset.errors)}")
          {:error, changeset}
      end
    rescue
      e ->
        # The action itself has already happened; say so loudly, don't crash.
        Logger.error("Audit event #{action} not recorded: #{Exception.message(e)}")
        {:error, e}
    end
  end

  @doc """
  The most recent events, newest first, with their users loaded.

  Options: `:limit` (default 50), `:user_id`, `:action`.
  """
  def list_recent(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)

    Event
    |> maybe_filter(:user_id, Keyword.get(opts, :user_id))
    |> maybe_filter(:action, Keyword.get(opts, :action))
    |> order_by(desc: :inserted_at, desc: :id)
    |> limit(^limit)
    |> preload(:user)
    |> Repo.all()
  end

  defp maybe_filter(query, _field, nil), do: query
  defp maybe_filter(query, field, value), do: where(query, [e], field(e, ^field) == ^value)

  defp user_id(%User{id: id}), do: id
  defp user_id(id) when is_integer(id), do: id
  defp user_id(nil), do: nil

  defp format_ip(nil), do: nil
  defp format_ip(ip) when is_binary(ip), do: ip
  defp format_ip(ip) when is_tuple(ip), do: ip |> :inet.ntoa() |> to_string()
end
