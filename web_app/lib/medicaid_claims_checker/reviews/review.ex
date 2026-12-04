defmodule MedicaidClaimsChecker.Reviews.Review do
  @moduledoc """
  One row of `claim_reviews`: a BA's decision on a claim, a second BA's
  sign-off of a referral, a request to reopen a final review, or a second
  BA's approval or refusal of that request. Rows are only ever added (the database refuses
  changes and deletions). See `MedicaidClaimsChecker.Reviews`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @decision_outcomes ~w(problem_confirmed legitimate needs_more_info refer_for_investigation)
  @sign_off_outcomes ~w(signed_off returned)
  @reopen_sign_off_outcomes ~w(reopen_approved reopen_refused)
  @kinds ~w(decision sign_off reopen reopen_sign_off)
  @reasons ~w(flagged not_assessed random_audit)

  schema "claim_reviews" do
    field :kind, :string
    field :outcome, :string
    field :reason, :string
    field :rule_opinions, :map, default: %{}
    field :note, :string
    field :snapshot, :map, default: %{}

    belongs_to :edi_file, MedicaidClaimsChecker.Claims.EdiFile
    belongs_to :user, MedicaidClaimsChecker.Accounts.User
    belongs_to :confirms_review, __MODULE__

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def decision_outcomes, do: @decision_outcomes
  def sign_off_outcomes, do: @sign_off_outcomes
  def reopen_sign_off_outcomes, do: @reopen_sign_off_outcomes

  @doc false
  def changeset(review, attrs) do
    review
    |> cast(attrs, [:edi_file_id, :user_id, :kind, :outcome, :reason, :confirms_review_id, :rule_opinions, :note, :snapshot])
    |> validate_required([:edi_file_id, :user_id, :kind, :outcome, :reason])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:reason, @reasons)
    |> validate_kind()
    |> validate_length(:note, max: 5_000)
    |> foreign_key_constraint(:edi_file_id)
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:confirms_review_id)
    |> unique_constraint(:confirms_review_id,
      name: :claim_reviews_confirms_review_id_index,
      message: "has already been answered"
    )
    |> check_constraint(:outcome, name: :claim_reviews_kind_outcome)
  end

  defp validate_kind(changeset) do
    case get_field(changeset, :kind) do
      "decision" ->
        validate_inclusion(changeset, :outcome, @decision_outcomes)

      "sign_off" ->
        changeset
        |> validate_inclusion(:outcome, @sign_off_outcomes)
        |> validate_required([:confirms_review_id])

      "reopen" ->
        changeset
        |> validate_inclusion(:outcome, ["reopen_requested"])
        |> validate_required([:confirms_review_id])

      "reopen_sign_off" ->
        changeset
        |> validate_inclusion(:outcome, @reopen_sign_off_outcomes)
        |> validate_required([:confirms_review_id])

      _ ->
        changeset
    end
  end
end
