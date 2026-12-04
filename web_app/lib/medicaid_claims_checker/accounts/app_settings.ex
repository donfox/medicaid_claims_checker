defmodule MedicaidClaimsChecker.Accounts.AppSettings do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:key, :string, autogenerate: false}
  schema "app_settings" do
    field :registration_open, :boolean, default: false
    # Random audit sample: percent of clean claims picked; nil = the default
    # (MedicaidClaimsChecker.Reviews.audit_sample_percent/0).
    field :audit_sample_percent, :decimal
    timestamps(type: :utc_datetime)
  end

  def changeset(settings, attrs) do
    settings
    |> cast(attrs, [:registration_open])
    |> validate_required([:registration_open])
  end

  def audit_sample_changeset(settings, attrs) do
    settings
    |> cast(attrs, [:audit_sample_percent])
    |> validate_required([:audit_sample_percent], message: "enter a percentage")
    |> validate_number(:audit_sample_percent,
      greater_than_or_equal_to: 0,
      less_than_or_equal_to: 100,
      message: "must be between 0 and 100"
    )
    |> update_change(:audit_sample_percent, &Decimal.round(&1, 2))
    |> check_constraint(:audit_sample_percent,
      name: :app_settings_audit_sample_percent_range,
      message: "must be between 0 and 100"
    )
  end
end
