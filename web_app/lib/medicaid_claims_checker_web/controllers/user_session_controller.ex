defmodule MedicaidClaimsCheckerWeb.UserSessionController do
  use MedicaidClaimsCheckerWeb, :controller

  alias MedicaidClaimsChecker.Accounts
  alias MedicaidClaimsChecker.Accounts.User
  alias MedicaidClaimsChecker.Audit
  alias MedicaidClaimsCheckerWeb.UserAuth

  def new(conn, _params) do
    email = get_in(conn.assigns, [:current_scope, Access.key(:user), Access.key(:email)])
    form = Phoenix.Component.to_form(%{"email" => email}, as: "user")

    render(conn, :new, form: form)
  end

  # email or username + password login
  def create(conn, %{"user" => %{"email" => login, "password" => password} = user_params}) do
    if user = Accounts.get_user_by_login_and_password(login, password) do
      Audit.record(user, "user.logged_in", target: {"user", user.id}, ip: conn.remote_ip)

      conn
      |> put_flash(:info, "Welcome back, #{User.full_name(user)}")
      |> UserAuth.log_in_user(user, user_params)
    else
      record_failed_login(conn, login)
      form = Phoenix.Component.to_form(user_params, as: "user")

      # In order to prevent user enumeration attacks, don't disclose whether the email is registered.
      # The app sends no email: a user with no password, or who has forgotten
      # it, gets a password link from an admin.
      conn
      |> put_flash(
        :error,
        "Invalid email or password. If you don't have a password yet, or have forgotten it, ask an administrator."
      )
      |> render(:new, form: form)
    end
  end

  def delete(conn, _params) do
    case conn.assigns[:current_scope] do
      %{user: %User{} = user} ->
        Audit.record(user, "user.logged_out", target: {"user", user.id}, ip: conn.remote_ip)

      _ ->
        :ok
    end

    conn
    |> put_flash(:info, "Logged out successfully.")
    |> UserAuth.log_out_user()
  end

  # Nobody is logged in, so the row has no user. When the login names a real
  # account, that account is the target, which shows repeated attempts on it.
  # What was typed is never stored: people sometimes type a password there.
  defp record_failed_login(conn, login) do
    target =
      case Accounts.get_user_by_login(login) do
        %User{id: id} -> {"user", id}
        nil -> nil
      end

    Audit.record(nil, "user.login_failed", target: target, ip: conn.remote_ip)
  end
end
