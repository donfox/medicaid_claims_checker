defmodule MedicaidClaimsCheckerWeb.ClaimFormat do
  @moduledoc """
  How a claim's details are worded and styled, shared by the claim page and
  the claim report so both say the same thing.
  """

  alias MedicaidClaimsChecker.Reviews
  alias MedicaidClaimsChecker.Accounts.User

  # What the findings section says when no rule was triggered.
  def no_findings_message(file, findings) do
    cond do
      file.status == "not_assessed" ->
        {:amber, not_assessed_message(file)}

      file.status == "translated" and file.batch.status == "failed" ->
        {:gray, "Evaluation did not run: the rules engine was unavailable when this batch was processed."}

      file.status == "translated" ->
        {:gray, "Not evaluated yet."}

      findings.not_checked != [] ->
        {:gray, "No rules triggered, but some rules could not be checked (below)."}

      true ->
        {:green, "No rules triggered."}
    end
  end

  @doc "Why a not-assessed claim was not checked, and that it is not clean."
  def not_assessed_message(file),
    do:
      "Not assessed: the rules engine could not check this claim (#{file.error_message}). " <>
        "It is not clean: a BA must review it."

  # One line saying where the claim's review stands.
  def review_status_text(%{state: :none}), do: "No decision yet."
  def review_status_text(%{state: :open, decision: d}), do: "Open: #{who_when(d)} asked for more information."

  def review_status_text(%{state: :awaiting_sign_off, decision: d}),
    do: "Referred for investigation by #{who_when(d)}; waiting for a second BA to sign off."

  def review_status_text(%{state: :returned, sign_off: s}),
    do: "Open: the referral was returned by #{who_when(s)}. A new decision is needed."

  def review_status_text(%{state: :reopen_requested, reopen: r, final: f}),
    do: "#{review_status_text(f)} #{reviewer(r)} asked to reopen it on #{format_time(r.inserted_at)}; waiting for a second BA."

  def review_status_text(%{state: :reopened, reopen_sign_off: a}),
    do: "Reopened: approved by #{who_when(a)}. A new decision is needed."

  def review_status_text(%{state: :final, decision: d, sign_off: s}),
    do: "Final: referred for investigation by #{who_when(d)}, signed off by #{who_when(s)}."

  def review_status_text(%{state: :final, decision: d}),
    do: "Final: #{Reviews.outcome_label(d.outcome)}, by #{who_when(d)}."

  defp who_when(review), do: "#{reviewer(review)} on #{format_time(review.inserted_at)}"

  # The name, with the email so two BAs with the same name are told apart.
  def reviewer(%{user: %User{} = user}) do
    case User.full_name(user) do
      email when email == user.email -> email
      name -> "#{name} (#{user.email})"
    end
  end

  def risk_class("CriticalRisk"), do: "bg-red-100 text-red-800"
  def risk_class("HighRisk"), do: "bg-orange-100 text-orange-800"
  def risk_class("MediumRisk"), do: "bg-yellow-100 text-yellow-800"
  def risk_class("LowRisk"), do: "bg-green-100 text-green-900"
  def risk_class(_), do: "bg-gray-100 text-gray-800"

  def action_class("REJECT"), do: "bg-red-200 text-red-800"
  def action_class("FRAUD"), do: "bg-orange-200 text-orange-800"
  def action_class("REVIEW"), do: "bg-yellow-200 text-yellow-800"
  def action_class(_), do: "bg-gray-200 text-gray-700"

  def format_time(nil), do: nil
  # The same zone and format as Jobs History.
  def format_time(%DateTime{} = t),
    do: t |> DateTime.shift_zone!("America/New_York") |> Calendar.strftime("%b %d, %Y %I:%M %p %Z")

  # Stored without a zone, in UTC.
  def format_time(%NaiveDateTime{} = t), do: t |> DateTime.from_naive!("Etc/UTC") |> format_time()

  def or_dash(nil), do: "—"
  def or_dash(value), do: value
end
