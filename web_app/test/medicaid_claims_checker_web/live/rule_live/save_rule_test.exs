defmodule MedicaidClaimsCheckerWeb.RuleLive.SaveRuleTest do
  # Saving a rule on the Rules page: the rule and its catalogue entry are
  # saved together or not at all, an engine error never crashes the page,
  # and one text holds exactly one rule.
  use MedicaidClaimsCheckerWeb.ConnCase

  import Phoenix.LiveViewTest

  alias MedicaidClaimsChecker.AccountsFixtures
  alias MedicaidClaimsChecker.Claims
  alias MedicaidClaimsChecker.Claims.{BusinessRule, RuleCatalogue}
  alias MedicaidClaimsChecker.Repo

  @text ~s|RULE new_rule "New" WHEN financial.claim_amount > 2000 THEN REQUIRE_REVIEW "r";|

  setup %{conn: conn} do
    bypass = Bypass.open()

    Application.put_env(
      :medicaid_claims_checker,
      :rule_engine_url,
      "http://localhost:#{bypass.port}"
    )

    on_exit(fn -> Application.delete_env(:medicaid_claims_checker, :rule_engine_url) end)

    # One active rule, so check-redundancy is always called.
    Repo.update_all(BusinessRule, set: [active: false])

    {:ok, _} =
      Claims.create_business_rule(%{
        name: "existing_rule",
        rule_text: ~s|RULE existing_rule "E" WHEN financial.claim_amount > 1000 THEN REJECT "x";|,
        active: true
      })

    parse_returns(bypass, 1)
    redundancy_replies(bypass, 200, ~s|{"success":true,"matches":[]}|)

    user = AccountsFixtures.user_fixture()
    %{conn: log_in_user(conn, user), bypass: bypass}
  end

  defp parse_returns(bypass, rule_count) do
    Bypass.stub(bypass, "POST", "/api/parse-rule", fn conn ->
      body = Jason.encode!(%{"success" => true, "rule" => List.duplicate(%{}, rule_count)})
      conn |> Plug.Conn.put_resp_content_type("application/json") |> Plug.Conn.resp(200, body)
    end)
  end

  defp redundancy_replies(bypass, status, body) do
    Bypass.stub(bypass, "POST", "/api/check-redundancy", fn conn ->
      conn |> Plug.Conn.put_resp_content_type("application/json") |> Plug.Conn.resp(status, body)
    end)
  end

  defp submit(conn, name, text \\ @text) do
    {:ok, view, _html} = live(conn, ~p"/rules")

    html =
      view
      |> form("#catalog-rule-form", %{"catalog" => %{"name" => name, "text" => text}})
      |> render_submit()

    {view, html}
  end

  defp entry(name), do: Repo.get_by(RuleCatalogue, name: name)

  test "a name another catalogue entry uses saves nothing and says so", %{conn: conn} do
    {:ok, _} =
      Claims.create_catalogue_entry(%{
        name: "SomeModel",
        description: "",
        entry_type: "ML Model",
        status: "Active",
        editable: false,
        removable: false,
        redundant: false,
        db_access: false
      })

    {_view, html} = submit(conn, "SomeModel")

    assert html =~ "Could not save rule: name has already been taken"
    assert Claims.get_business_rule_by_name("SomeModel") == nil
    assert entry("SomeModel").entry_type == "ML Model"
  end

  test "renaming a rule to a taken name leaves the rule and its entry as they were", %{conn: conn} do
    {_view, _html} = submit(conn, "MyRule")
    my_entry = entry("MyRule")

    {:ok, _} =
      Claims.create_catalogue_entry(%{
        name: "Taken",
        description: "",
        entry_type: "ML Model",
        status: "Active",
        editable: false,
        removable: false,
        redundant: false,
        db_access: false
      })

    {:ok, view, _html} = live(conn, ~p"/rules")
    render_click(view, "select_catalog_rule", %{"id" => to_string(my_entry.id)})

    html =
      view
      |> form("#catalog-rule-form", %{"catalog" => %{"name" => "Taken", "text" => @text}})
      |> render_submit()

    assert html =~ "Could not save rule: name has already been taken"
    assert Claims.get_business_rule_by_name("MyRule")
    assert entry("MyRule")
  end

  test "an engine error from the redundancy check doesn't crash the page; the rule saves with a note",
       %{conn: conn, bypass: bypass} do
    redundancy_replies(bypass, 429, ~s|{"error":"rate limited"}|)

    {_view, html} = submit(conn, "RateLimited")

    assert html =~ "The redundancy check could not run (the rules engine answered HTTP 429)"
    assert Claims.get_business_rule_by_name("RateLimited").active
    assert entry("RateLimited").entry_type == "BA Rule"
  end

  test "a text holding two rules is refused", %{conn: conn, bypass: bypass} do
    parse_returns(bypass, 2)

    {_view, html} =
      submit(conn, "Pair", @text <> "\n" <> String.replace(@text, "new_rule", "other"))

    assert html =~ "This text holds 2 rules"
    assert Claims.get_business_rule_by_name("Pair") == nil
  end

  describe "the name after RULE" do
    test "a name another rule's text already uses is refused, and nothing is saved", %{conn: conn} do
      text = ~s|RULE existing_rule "Other logic" WHEN financial.claim_amount > 5 THEN REJECT "y";|

      {_view, html} = submit(conn, "Clash", text)

      assert html =~
               "Could not save rule: Another rule (existing_rule) already uses the name existing_rule."

      assert html =~ "Give this rule a different name after RULE."
      assert Claims.get_business_rule_by_name("Clash") == nil
      assert entry("Clash") == nil
    end

    test "the comparison ignores case", %{conn: conn} do
      text = ~s|RULE Existing_Rule "E" WHEN financial.claim_amount > 5 THEN REJECT "y";|

      {_view, html} = submit(conn, "CaseClash", text)

      assert html =~ "Another rule (existing_rule) already uses the name Existing_Rule."
      assert Claims.get_business_rule_by_name("CaseClash") == nil
    end

    test "the name the engine reports is the one checked", %{conn: conn, bypass: bypass} do
      Bypass.stub(bypass, "POST", "/api/parse-rule", fn conn ->
        body = Jason.encode!(%{"success" => true, "rule" => [%{"ruleName" => "existing_rule"}]})
        conn |> Plug.Conn.put_resp_content_type("application/json") |> Plug.Conn.resp(200, body)
      end)

      {_view, html} = submit(conn, "EngineName")

      assert html =~ "Another rule (existing_rule) already uses the name existing_rule."
    end

    test "an inactive rule's name counts too", %{conn: conn} do
      Repo.update_all(BusinessRule, set: [active: false])
      text = ~s|RULE existing_rule "E" WHEN financial.claim_amount > 5 THEN REJECT "y";|

      {_view, html} = submit(conn, "InactiveClash", text)

      assert html =~ "Another rule (existing_rule) already uses the name existing_rule."
    end

    test "saving a rule again under its own name is allowed", %{conn: conn} do
      {_view, _html} = submit(conn, "MyRule")
      my_entry = entry("MyRule")
      changed = String.replace(@text, "> 2000", "> 3000")

      {:ok, view, _html} = live(conn, ~p"/rules")
      render_click(view, "select_catalog_rule", %{"id" => to_string(my_entry.id)})

      html =
        view
        |> form("#catalog-rule-form", %{"catalog" => %{"name" => "MyRule", "text" => changed}})
        |> render_submit()

      refute html =~ "already uses the name"
      assert Claims.get_business_rule_by_name("MyRule").rule_text =~ "> 3000"
    end
  end

  test "opening a rule leaves WHEN and THEN inside its messages alone", %{conn: conn} do
    text =
      ~s|RULE q "Paid WHEN closed" WHEN financial.claim_amount > 1 THEN REJECT "Stop THEN review";|

    {_view, _html} = submit(conn, "Quoted", text)

    {:ok, view, _html} = live(conn, ~p"/rules")
    html = render_click(view, "select_catalog_rule", %{"id" => to_string(entry("Quoted").id)})

    assert html =~ "Paid WHEN closed"
    assert html =~ "Stop THEN review"
  end

  test "clicking a rule's name in the list shows it in the Create / Edit form", %{conn: conn} do
    {_view, _html} = submit(conn, "Clickable", @text)

    {:ok, view, html} = live(conn, ~p"/rules")
    assert html =~ ~s(id="catalog-click-hint")

    id = entry("Clickable").id

    html =
      view
      |> element(~s(#catalog-entry-#{id} button[title="Show this rule in the Create / Edit Rule form"]))
      |> render_click()

    assert html =~ "Editing BA Rule"
    assert html =~ "financial.claim_amount &gt; 2000"
  end

  test "adding, changing, switching off and removing a rule are each audited", %{conn: conn} do
    import Ecto.Query
    alias MedicaidClaimsChecker.Audit.Event

    {_view, _html} = submit(conn, "Audited")
    my_entry = entry("Audited")
    changed = String.replace(@text, "> 2000", "> 3000")

    {:ok, view, _html} = live(conn, ~p"/rules")
    render_click(view, "select_catalog_rule", %{"id" => to_string(my_entry.id)})

    view
    |> form("#catalog-rule-form", %{"catalog" => %{"name" => "Audited", "text" => changed}})
    |> render_submit()

    render_click(view, "toggle_catalog_rule_active", %{"id" => to_string(my_entry.id)})
    render_click(view, "delete_catalog_rule", %{"id" => to_string(my_entry.id)})

    events = Repo.all(from(e in Event, where: e.target_type == "catalogue_entry", order_by: e.id))
    assert Enum.map(events, & &1.action) == ~w(rule.created rule.updated rule.status_changed rule.deleted)
    assert Enum.all?(events, &(&1.target_id == "#{my_entry.id}" and &1.user_id != nil))

    [created, updated, switched, _deleted] = events
    assert created.details["rule_text"] =~ "> 2000"
    assert updated.details["previous_rule_text"] =~ "> 2000"
    assert updated.details["rule_text"] =~ "> 3000"
    assert switched.details == %{"name" => "Audited", "from" => "Active", "to" => "Inactive"}
  end
end
