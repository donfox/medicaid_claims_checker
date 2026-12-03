defmodule MedicaidClaimsChecker.Reviews.Assignment do
  @moduledoc """
  One row of `claim_assignments`: the BA who has taken a claim from the
  review queue. At most one per claim. See `MedicaidClaimsChecker.Reviews`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  schema "claim_assignments" do
    belongs_to :edi_file, MedicaidClaimsChecker.Claims.EdiFile
    belongs_to :user, MedicaidClaimsChecker.Accounts.User

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @doc false
  def changeset(assignment, attrs) do
    assignment
    |> cast(attrs, [:edi_file_id, :user_id])
    |> validate_required([:edi_file_id, :user_id])
    |> foreign_key_constraint(:edi_file_id)
    |> foreign_key_constraint(:user_id)
    |> unique_constraint(:edi_file_id, message: "is already assigned")
  end
end
