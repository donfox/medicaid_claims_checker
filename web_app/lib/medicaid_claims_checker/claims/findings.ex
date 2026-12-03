defmodule MedicaidClaimsChecker.Claims.Findings do
  @moduledoc """
  Reads the rules engine's stored report (`edi_files.evaluation_report`)
  into what a page shows: the risk, the triggered rules and the rules that
  could not be checked. Shared by Jobs History and the claim page, so both
  say the same thing about a claim.

  Findings are advisory: whether a claim is a problem is a BA's decision.
  """

  @doc """
  The findings for a claim with this report and `edi_files.status`.

  Returns a map with `:risk`, `:matched_rules`, `:weighted_score`,
  `:matched_results` (each `%{rule, detail, action}`) and `:not_checked`
  (each `%{rule, missing}`).
  """
  def from_report(report, status) do
    report = report || %{}

    %{
      risk: report["overallRisk"] || if(status == "not_assessed", do: "Not assessed", else: "N/A"),
      matched_rules: report["matchedRules"] || 0,
      weighted_score: report["weightedScore"] || 0,
      matched_results: matched_results(report),
      not_checked: not_checked_rules(report)
    }
  end

  defp matched_results(report) do
    (report["results"] || [])
    |> Enum.filter(& &1["resultMatched"])
    |> Enum.map(fn r ->
      %{rule: r["resultRuleName"], detail: r["resultDetails"], action: action_label(r["resultAction"])}
    end)
  end

  @doc "The short label for a rule's action in the engine's report."
  def action_label(%{"tag" => "RejectClaim'"}), do: "REJECT"
  def action_label(%{"tag" => "FlagFraud'"}), do: "FRAUD"
  def action_label(%{"tag" => "RequireReview'"}), do: "REVIEW"
  def action_label(%{"tag" => "CompositeAction'", "contents" => [first | _]}), do: action_label(first)
  def action_label(_), do: "UNKNOWN"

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
