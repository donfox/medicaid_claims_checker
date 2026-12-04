defmodule MedicaidClaimsChecker.Claims.EdiFile do
  use Ecto.Schema
  import Ecto.Changeset

  schema "edi_files" do
    field :filename, :string
    field :file_path, :string
    # The translated claim, as ingested. Never overwritten by evaluation.
    field :json_output, :map
    # The rules engine's report for the most recent evaluation (advisory).
    field :evaluation_report, :map
    # SHA-256 of the claim without its X12 envelope (Claims.Fingerprint).
    field :claim_fingerprint, :string
    field :status, :string
    field :error_message, :string
    field :error_details, :map
    field :processed_at, :utc_datetime
    # When the claim was picked for the random audit sample (set once, when
    # it is evaluated and comes out clean); nil if never.
    field :audit_sampled_at, :utc_datetime

    belongs_to :batch, MedicaidClaimsChecker.Claims.Batch

    timestamps(type: :utc_datetime)
  end

  def changeset(edi_file, attrs) do
    edi_file
    |> cast(attrs, [:filename, :file_path, :json_output, :evaluation_report, :claim_fingerprint, :status, :error_message, :error_details, :processed_at, :audit_sampled_at, :batch_id])
    |> validate_required([:filename, :file_path, :status, :batch_id])
    # Processing state only. Whether a claim is fraudulent is an analyst's
    # decision, never a file status set by the engine. "not_assessed": the
    # engine returned an error for this claim (e.g. a timeout), so its rules
    # were never checked; error_message says why.
    |> validate_inclusion(:status, ["translated", "evaluated", "not_assessed"])
    |> foreign_key_constraint(:batch_id)
  end
end
