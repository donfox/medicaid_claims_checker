defmodule MedicaidClaimsChecker.Reviews.AuditSampleReport do
  @moduledoc """
  The miss-rate report for the random audit sample (docs/CLAIM_REVIEW.md,
  "Random audit sample"): of the clean claims picked in a date range and
  decided by BAs, how many had a problem the rules missed.

  A picked claim counts as **missed by the rules** when its final review is
  *Problem confirmed*, or a referral for investigation a second BA signed
  off. It counts as **fine** when the final review is *Legitimate*. A
  request to reopen does not change that until it is approved; a reopened
  claim, like any other, is **still open** and left out of the rate.

  The rate comes with a 95% range (the Wilson score interval), because a
  1% sample gives few decided claims and a plain percentage would look
  more certain than it is.

  It reads nothing that names a member: only the claim's ID.
  """

  import Ecto.Query

  alias MedicaidClaimsChecker.{Repo, Reviews}
  alias MedicaidClaimsChecker.Claims.EdiFile
  alias MedicaidClaimsChecker.Reviews.Review

  @zone "America/New_York"

  # Below this many decided claims, the page says the estimate is rough.
  @few_decided 30

  def few_decided, do: @few_decided

  @doc """
  The report for claims picked from the start of `from` to the end of `to`
  (days in America/New_York).

  Returns a map: `:picked`, `:decided`, `:missed`, `:fine`, `:open`
  (counts), `:rate` and `:range` (`{low, high}`), as fractions from 0 to 1
  or nil when nothing is decided, and `:misses`, one map per missed claim
  (`:id`, `:claim_id`, `:outcome`, `:decided_at`), newest first.
  """
  def summary(%Date{} = from, %Date{} = to) do
    claims = picked_claims(from, to)
    reviews = reviews_by_claim(Enum.map(claims, & &1.id))

    classified =
      Enum.map(claims, fn claim ->
        status = Reviews.status(Map.get(reviews, claim.id, []))
        {claim, status, classify(status)}
      end)

    missed = for {claim, status, :missed} <- classified, do: miss_entry(claim, status)
    fine = Enum.count(classified, &(elem(&1, 2) == :fine))
    decided = length(missed) + fine

    %{
      picked: length(claims),
      decided: decided,
      missed: length(missed),
      fine: fine,
      open: length(claims) - decided,
      rate: if(decided > 0, do: length(missed) / decided),
      range: wilson(length(missed), decided),
      misses: Enum.sort_by(missed, & &1.decided_at, {:desc, DateTime})
    }
  end

  @doc false
  # The 95% Wilson score interval for `k` of `n`; nil when n is 0.
  def wilson(_k, 0), do: nil

  def wilson(k, n) do
    z = 1.96
    p = k / n
    denom = 1 + z * z / n
    center = (p + z * z / (2 * n)) / denom
    half = z * :math.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / denom
    {max(center - half, 0.0), min(center + half, 1.0)}
  end

  defp classify(%{state: :final, decision: %{outcome: outcome}})
       when outcome in ["problem_confirmed", "refer_for_investigation"],
       do: :missed

  defp classify(%{state: :final}), do: :fine
  # The final review stands until a second BA approves reopening it.
  defp classify(%{state: :reopen_requested, final: final}), do: classify(final)
  defp classify(_open), do: :open

  defp miss_entry(claim, status) do
    # With a reopen request waiting, the final review it is about.
    status = Map.get(status, :final, status)
    final = Map.get(status, :sign_off) || status.decision

    %{
      id: claim.id,
      claim_id: claim.claim_id,
      outcome: status.decision.outcome,
      decided_at: final.inserted_at
    }
  end

  defp picked_claims(from, to) do
    starts = day_start(from)
    ends = to |> Date.add(1) |> day_start()

    from(f in EdiFile,
      where: not is_nil(f.audit_sampled_at) and f.audit_sampled_at >= ^starts and f.audit_sampled_at < ^ends,
      select: %{id: f.id, claim_id: fragment("?->>'claim_id'", f.json_output)}
    )
    |> Repo.all()
  end

  # Each claim's reviews, newest first, as Reviews.status/1 expects.
  defp reviews_by_claim([]), do: %{}

  defp reviews_by_claim(ids) do
    from(r in Review,
      where: r.edi_file_id in ^ids,
      order_by: [desc: r.inserted_at, desc: r.id]
    )
    |> Repo.all()
    |> Enum.group_by(& &1.edi_file_id)
  end

  defp day_start(date),
    do: date |> DateTime.new!(~T[00:00:00], @zone) |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second)
end
