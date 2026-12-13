defmodule Bonfire.Federate.ActivityPub.FederationSettingsTest do
  @moduledoc "The federation extension's instance settings page: the federation mode, and whether other servers must sign their requests."
  use Bonfire.Federate.ActivityPub.ConnCase, async: false

  @moduletag :ui

  @path "/settings/instance/bonfire_federate_activitypub"
  # the generated row of the declared key: radios, as its labels are over 30 characters (`Bonfire.UI.Common.DeclaredSettingLive.enum_widget/1`)
  # the row's form, so a radio chosen within it is in a form that saves on change
  @row "form[data-scope='#{Bonfire.UI.Common.DeclaredSettingLive.dom_id([:activity_pub, :reject_unsigned])}']"

  # what the instance asks of servers fetching from it: not at all, all but public profiles (which is what having it on meant before it was a choice, stored as `true`), or everything
  describe "Require authentication from federated servers" do
    setup do
      previous = Application.get_env(:activity_pub, :reject_unsigned)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:activity_pub, :reject_unsigned),
          else: Application.put_env(:activity_pub, :reject_unsigned, previous)
      end)

      account = fake_account!()
      {:ok, conn: conn(user: fake_admin!(account), account: account)}
    end

    test "an instance that had it switched on shows it as required except for public profiles",
         %{conn: conn} do
      Application.put_env(:activity_pub, :reject_unsigned, true)

      conn
      |> visit(@path)
      |> wait_async()
      |> assert_has(@row <> " label", text: "Not required")
      |> assert_has(@row <> " label", text: "Required for everything")
      |> assert_has(@row <> " label", text: "Required, except for public profiles")
      |> assert_has(@row <> " input[type=radio][value=true][checked]")
    end

    test "an admin can require it for everything, or for all but public profiles", %{conn: conn} do
      Application.put_env(:activity_pub, :reject_unsigned, false)

      session =
        conn
        |> visit(@path)
        |> wait_async()
        |> within(@row, &choose(&1, "Required for everything"))

      assert ActivityPub.Config.signed_fetch_required() == :all

      within(session, @row, &choose(&1, "Required, except for public profiles"))

      assert ActivityPub.Config.signed_fetch_required() == :except_public_actors
    end
  end

  describe "Instance federation-mode selector (#2056)" do
    setup do
      # the saved mode lands in Application env, which the sandbox doesn't roll back: put back what was there, without the DB, since `on_exit` runs after the test's sandbox connection is gone
      instance_config = Application.get_env(:activity_pub, :instance)
      on_exit(fn -> Application.put_env(:activity_pub, :instance, instance_config) end)

      # this never reset anything: the `Settings.set` inside it queries the DB from a process the sandbox no longer allows, and the unawaited Task hides the failure
      # on_exit(fn ->
      #   parent = self()
      #
      #   Task.start(fn ->
      #     Ecto.Adapters.SQL.Sandbox.allow(Bonfire.Common.Repo, parent, self())
      #     Bonfire.Federate.ActivityPub.set_allowlist_only(:instance, false)
      #   end)
      # end)

      account = fake_account!()
      admin = fake_admin!(account)
      conn = conn(user: admin, account: account)
      {:ok, conn: conn, admin: admin, account: account}
    end

    test "all four federation-mode cards are offered", %{conn: conn} do
      {:ok, view, _html} = live(conn, @path)

      for value <- ["true", "allowlist_only", "manual", "false"] do
        assert view
               |> has_element?("input[name='activity_pub[instance][federating]'][value=#{value}]"),
               "expected a federation-mode card with value=#{value}"
      end
    end

    # saved instance setting -> {radio card `value` pre-selected, computed federation_mode}
    @mode_cases [
      {true, "true", true},
      {:allowlist_only, "allowlist_only", :allowlist_only},
      {:manual, "manual", nil},
      {false, "false", false}
    ]

    for {stored, expected_value, expected_mode} <- @mode_cases do
      @stored stored
      @expected_value expected_value
      @expected_mode expected_mode

      test "highlights the #{inspect(@stored)} card and only that one (#2056)", %{conn: conn} do
        Bonfire.Common.Settings.set([activity_pub: [instance: [federating: @stored]]],
          scope: :instance,
          skip_boundary_check: true
        )

        {:ok, view, _html} = live(conn, @path)

        assert view
               |> has_element?(
                 "input[name='activity_pub[instance][federating]'][value=#{@expected_value}][checked]"
               ),
               "expected the #{@expected_value} card to be checked"

        # none of the other cards may be checked
        for other <- ["true", "allowlist_only", "manual", "false"], other != @expected_value do
          refute view
                 |> has_element?(
                   "input[name='activity_pub[instance][federating]'][value=#{other}][checked]"
                 ),
                 "did not expect the #{other} card to be checked"
        end
      end

      test "clicking the #{inspect(@stored)} card persists it (and stays highlighted on reload)",
           %{conn: conn} do
        # start from a different mode so the change is meaningful
        Bonfire.Common.Settings.set([activity_pub: [instance: [federating: true]]],
          scope: :instance,
          skip_boundary_check: true
        )

        {:ok, view, _html} = live(conn, @path)

        # selecting a card fires the form's phx-change → Settings:set
        view
        |> element("form[data-scope=set_federation]")
        |> render_change(%{
          "scope" => "instance",
          "activity_pub" => %{"instance" => %{"federating" => @expected_value}}
        })

        # the change must actually persist as the computed instance federation_mode
        assert Bonfire.Federate.ActivityPub.federation_mode() == @expected_mode,
               "expected federation_mode() to be #{inspect(@expected_mode)} after saving"

        # ...and a fresh mount must reflect the saved choice
        {:ok, reloaded, _html} = live(conn, @path)

        assert reloaded
               |> has_element?(
                 "input[name='activity_pub[instance][federating]'][value=#{@expected_value}][checked]"
               ),
               "expected the #{@expected_value} card to remain checked after saving"
      end
    end

    test "a mode saved by an earlier test doesn't outlive it" do
      assert Bonfire.Federate.ActivityPub.federation_mode() == true,
             "the instance mode is kept in Application env, which the sandbox doesn't roll back, so whatever a test here saved must be undone when it ends or every test after it runs with federation off"
    end
  end
end
