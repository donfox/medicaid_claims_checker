defmodule MedicaidClaimsChecker.Claims.Batch do
  use Ecto.Schema
  import Ecto.Changeset

  schema "batches" do
    field :batch_id, :string
    field :batch_name, :string
    field :source, :string
    field :file_count, :integer
    field :status, :string, default: "pending"
    field :started_at, :utc_datetime
    field :completed_at, :utc_datetime
    # Files and claims refused because they were already submitted, each
    # naming the earlier batch (see Claims.ingest_batch/1).
    field :duplicates, {:array, :map}, default: []
    # Files (or claims split from them) a scheduled fetch could not read,
    # each %{"filename" => ..., "reason" => ...}.
    field :rejected_files, {:array, :map}, default: []

    # The user who uploaded it; empty for a scheduled fetch.
    belongs_to :uploaded_by, MedicaidClaimsChecker.Accounts.User

    has_many :edi_files, MedicaidClaimsChecker.Claims.EdiFile, foreign_key: :batch_id

    timestamps(type: :utc_datetime)
  end

  def changeset(batch, attrs) do
    batch
    |> cast(attrs, [:batch_id, :batch_name, :source, :file_count, :status, :started_at, :completed_at, :duplicates, :rejected_files, :uploaded_by_id])
    |> validate_required([:batch_id, :file_count, :status])
    |> validate_inclusion(:status, ["pending", "processing", "completed", "failed"])
    |> unique_constraint(:batch_id)
    |> foreign_key_constraint(:uploaded_by_id)
  end
end
