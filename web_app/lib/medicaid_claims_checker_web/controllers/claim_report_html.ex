defmodule MedicaidClaimsCheckerWeb.ClaimReportHTML do
  use MedicaidClaimsCheckerWeb, :html

  import MedicaidClaimsCheckerWeb.ClaimFormat

  alias MedicaidClaimsChecker.Reviews
  alias MedicaidClaimsChecker.Accounts.User

  embed_templates "claim_report_html/*"

  defp person(%User{} = user) do
    case User.full_name(user) do
      email when email == user.email -> email
      name -> "#{name} (#{user.email})"
    end
  end
end
