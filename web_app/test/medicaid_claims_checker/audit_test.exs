defmodule MedicaidClaimsChecker.AuditTest do
  use MedicaidClaimsChecker.DataCase, async: true

  import ExUnit.CaptureLog

  alias MedicaidClaimsChecker.{AccountsFixtures, Audit, Repo}
  alias MedicaidClaimsChecker.Audit.Event

  setup do
    %{user: AccountsFixtures.user_fixture()}
  end

  test "records who did what, to what, from where", %{user: user} do
    {:ok, event} =
      Audit.record(user, "admin.user_active_changed",
        target: {"user", 42},
        details: %{"active" => false},
        ip: {127, 0, 0, 1}
      )

    event = Repo.get!(Event, event.id)
    assert event.user_id == user.id
    assert event.action == "admin.user_active_changed"
    assert {event.target_type, event.target_id} == {"user", "42"}
    assert event.details == %{"active" => false}
    assert event.ip == "127.0.0.1"
    assert event.inserted_at
  end

  test "an action with nobody logged in has no user" do
    {:ok, event} = Audit.record(nil, "user.login_failed")
    assert event.user_id == nil
    assert event.target_type == nil
  end

  test "an unknown action is a programming error", %{user: user} do
    assert_raise ArgumentError, ~r/unknown audit action/, fn ->
      Audit.record(user, "user.did_something")
    end
  end

  test "a row that can't be written is logged, not raised" do
    log =
      capture_log(fn ->
        assert {:error, _} = Audit.record(-1, "user.logged_in")
      end)

    assert log =~ "Audit event user.logged_in not recorded"
  end

  test "every action has words for the Admin page" do
    for action <- Audit.actions() do
      refute Audit.action_label(action) == action
    end
  end

  describe "rows are only ever added" do
    test "the database refuses a change", %{user: user} do
      {:ok, event} = Audit.record(user, "user.logged_in")

      assert_raise Postgrex.Error, ~r/cannot be changed or deleted/, fn ->
        event |> Ecto.Changeset.change(action: "user.logged_out") |> Repo.update!()
      end
    end

    test "the database refuses a deletion", %{user: user} do
      {:ok, event} = Audit.record(user, "user.logged_in")

      assert_raise Postgrex.Error, ~r/cannot be changed or deleted/, fn ->
        Repo.delete!(event)
      end
    end

    test "a user with audit rows can't be deleted", %{user: user} do
      {:ok, _} = Audit.record(user, "user.logged_in")

      assert_raise Ecto.ConstraintError, ~r/audit_events_user_id_fkey/, fn ->
        Repo.delete!(user)
      end
    end
  end

  describe "list_recent/1" do
    test "newest first, filtered by user, limited", %{user: user} do
      other = AccountsFixtures.user_fixture()
      {:ok, first} = Audit.record(user, "user.logged_in")
      {:ok, _} = Audit.record(other, "user.logged_in")
      {:ok, last} = Audit.record(user, "user.logged_out")

      assert [last.id, first.id] == Enum.map(Audit.list_recent(user_id: user.id), & &1.id)
      assert [%{user: %{id: id}}] = Audit.list_recent(limit: 1)
      assert id == user.id
      assert [_] = Audit.list_recent(action: "user.logged_out")
    end
  end
end
