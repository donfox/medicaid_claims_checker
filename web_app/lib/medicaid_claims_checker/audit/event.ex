defmodule MedicaidClaimsChecker.Audit.Event do
  @moduledoc """
  One row of the audit log: who did what, to what, and when. Written only by
  `MedicaidClaimsChecker.Audit.record/3`; the database refuses changes and
  deletions.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias MedicaidClaimsChecker.Accounts.User

  schema "audit_events" do
    belongs_to(:user, User)
    field(:action, :string)
    field(:target_type, :string)
    field(:target_id, :string)
    field(:details, :map, default: %{})
    field(:ip, :string)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc false
  def changeset(event, attrs, actions) do
    event
    |> cast(attrs, [:user_id, :action, :target_type, :target_id, :details, :ip])
    |> validate_required([:action])
    |> validate_inclusion(:action, actions)
  end
end
