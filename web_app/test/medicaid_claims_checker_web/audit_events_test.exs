defmodule MedicaidClaimsCheckerWeb.AuditEventsTest do
  # Each action the audit log covers leaves one row, with the right user and
  # target, and nothing it must not hold (typed logins, passwords, file names).
  use MedicaidClaimsCheckerWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest
  import MedicaidClaimsChecker.AccountsFixtures

  alias MedicaidClaimsChecker.{Accounts, Audit, Repo}
  alias MedicaidClaimsChecker.Audit.Event

  defp events(action), do: Repo.all(from(e in Event, where: e.action == ^action, order_by: e.id))

  defp only_event(action) do
    assert [event] = events(action)
    event
  end

  describe "logins" do
    setup do
      %{user: user_fixture() |> set_password()}
    end

    test "a login is recorded with the user and the browser's address", %{conn: conn, user: user} do
      post(conn, ~p"/users/log-in", %{
        "user" => %{"email" => user.email, "password" => valid_user_password()}
      })

      event = only_event("user.logged_in")
      assert event.user_id == user.id
      assert {event.target_type, event.target_id} == {"user", "#{user.id}"}
      assert event.ip == "127.0.0.1"
    end

    test "a failed login on a real account targets that account, without a user",
         %{conn: conn, user: user} do
      post(conn, ~p"/users/log-in", %{"user" => %{"email" => user.email, "password" => "wrong"}})

      event = only_event("user.login_failed")
      assert event.user_id == nil
      assert {event.target_type, event.target_id} == {"user", "#{user.id}"}
    end

    test "what was typed on a failed login is never stored", %{conn: conn} do
      typed = "my secret password"
      post(conn, ~p"/users/log-in", %{"user" => %{"email" => typed, "password" => "x"}})

      event = only_event("user.login_failed")
      assert event.target_type == nil
      refute inspect(event) =~ typed
    end

    test "a logout is recorded", %{conn: conn, user: user} do
      conn |> log_in_user(user) |> delete(~p"/users/log-out")

      assert only_event("user.logged_out").user_id == user.id
    end
  end

  describe "settings" do
    setup :register_and_log_in_user

    test "an email change records the old and new address", %{conn: conn, user: user} do
      email = unique_user_email()
      put(conn, ~p"/users/settings", %{"action" => "update_email", "user" => %{"email" => email}})

      event = only_event("user.email_changed")
      assert event.user_id == user.id
      assert event.details == %{"from" => user.email, "to" => email}
    end

    test "a password change is recorded without the password", %{conn: conn, user: user} do
      new_password = "new valid password"

      put(conn, ~p"/users/settings", %{
        "action" => "update_password",
        "user" => %{"password" => new_password, "password_confirmation" => new_password}
      })

      event = only_event("user.password_changed")
      assert event.user_id == user.id
      refute inspect(event) =~ new_password
    end
  end

  describe "Admin page" do
    setup %{conn: conn} do
      {:ok, admin} = user_fixture() |> Accounts.set_user_admin(true)
      %{conn: log_in_user(conn, admin), admin: admin, other: user_fixture()}
    end

    test "deactivating a user is recorded and appears in the Audit Log",
         %{conn: conn, admin: admin, other: other} do
      {:ok, view, _html} = live(conn, ~p"/admin")
      render_click(view, "toggle_active", %{"id" => "#{other.id}"})

      event = only_event("admin.user_active_changed")
      assert event.user_id == admin.id
      assert {event.target_type, event.target_id} == {"user", "#{other.id}"}
      assert event.details == %{"active" => false}

      assert has_element?(view, "#audit-event-#{event.id}", "Activated or deactivated a user")
      assert has_element?(view, "#audit-event-#{event.id}", "active: false")
    end

    test "registration, admin rights and password links are recorded",
         %{conn: conn, other: other} do
      {:ok, view, _html} = live(conn, ~p"/admin")
      render_click(view, "toggle_registration", %{})
      render_click(view, "toggle_admin", %{"id" => "#{other.id}"})
      render_click(view, "create_password_link", %{"id" => "#{other.id}"})

      assert only_event("admin.registration_changed").details["open"] in [true, false]
      assert only_event("admin.user_admin_changed").details == %{"admin" => true}
      assert only_event("admin.password_link_created").target_id == "#{other.id}"
    end

    test "the Audit Log filters by user", %{conn: conn, admin: admin, other: other} do
      {:ok, mine} = Audit.record(admin, "user.logged_in")
      {:ok, theirs} = Audit.record(other, "user.logged_in")

      {:ok, view, _html} = live(conn, ~p"/admin")
      assert has_element?(view, "#audit-event-#{theirs.id}")

      view |> form("#audit-filter", %{"user_id" => "#{admin.id}"}) |> render_change()

      assert has_element?(view, "#audit-event-#{mine.id}")
      refute has_element?(view, "#audit-event-#{theirs.id}")
    end

    test "a user who isn't an admin can't open the Audit Log", %{other: other} do
      conn = log_in_user(build_conn(), other)
      assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/admin")
    end
  end

  describe "Claims Intake" do
    setup :register_and_log_in_user

    test "an upload records the batch and counts, never file names", %{conn: conn, user: user} do
      claim = MedicaidClaimsChecker.TestData.read!("json_files/routine_office_visit.json")
      {:ok, view, _html} = live(conn, ~p"/")

      view
      |> file_input("#manual-upload-form", :manual_files, [
        %{name: "jane_doe_claim.json", content: claim, type: "application/json"}
      ])
      |> render_upload("jane_doe_claim.json")

      view |> form("#manual-upload-form") |> render_submit()

      event = only_event("claims.uploaded")
      assert event.user_id == user.id
      assert event.target_type == "batch"
      assert event.details == %{"format" => "json", "claims" => 1, "duplicates_refused" => 0}
      refute inspect(event) =~ "jane_doe"
    end
  end
end
