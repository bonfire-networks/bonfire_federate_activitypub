defmodule Bonfire.Federate.ActivityPub.GroupPageRedirectTest do
  @moduledoc """
  A server fetching a group's page with an ActivityPub `Accept` header is sent to the group's actor, as it is for a user's page (`actor_integration_test.exs`) and a post's: to our actor id for a group of ours, and to its id on its own server for a group we mirror.
  """
  use Bonfire.Federate.ActivityPub.ConnCase, async: false
  @moduletag :federation

  alias Bonfire.Common.URIs

  defp redirect_of(path) do
    build_conn()
    |> put_req_header("accept", "application/activity+json")
    |> get(path)
    |> redirected_to()
  end

  setup do
    owner = fake_user!()
    group = Bonfire.Classify.Simulate.fake_group!(owner, %{visibility: "global"})

    {:ok,
     owner: owner, group: group, actor_id: URIs.canonical_url(group, preload_if_needed: true)}
  end

  test "a group's page by its name goes to its actor", %{group: group, actor_id: actor_id} do
    # the positive first: the group has an actor id of its own here
    assert actor_id =~ URIs.base_url() <> "/pub/"

    assert redirect_of("/&#{group.character.username}") == actor_id
  end

  if !Bonfire.Common.Extend.extension_enabled?(:bonfire_ui_groups),
    do: @tag(skip: "opens `/group/`, which needs `bonfire_ui_groups`")

  test "a group's page by its id goes to its actor", %{group: group, actor_id: actor_id} do
    assert redirect_of("/group/#{group.id}") == actor_id
  end

  if !Bonfire.Common.Extend.extension_enabled?(:bonfire_ui_groups),
    do: @tag(skip: "opens a topic in its group's page, which needs `bonfire_ui_groups`")

  test "a topic's page inside its group goes to the topic, not the group", %{
    owner: owner,
    group: group,
    actor_id: group_actor_id
  } do
    # made by the group's owner: someone who may not create in the group is refused (`Categories.create/2`)
    topic =
      Bonfire.Classify.Simulate.fake_category!(owner, group, %{
        name: "Race reports",
        type: :topic
      })

    topic_id = URIs.canonical_url(topic, preload_if_needed: true)
    # the positive first: the topic has an id of its own here, which isn't the group's
    assert topic_id =~ URIs.base_url() <> "/pub/"
    refute topic_id == group_actor_id

    assert redirect_of(Bonfire.Classify.Web.GroupNavigation.topic_path(group, topic)) == topic_id
  end

  # Friendica asks like this. The page and the ActivityPub address have to agree on what such a request wants, or each sends it to the other forever
  for accept <- [
        "application/activity+json, */*",
        ~s(application/ld+json; profile="https://www.w3.org/ns/activitystreams", application/activity+json, */*),
        "application/json, */*"
      ] do
    test "a page sends a request that also accepts anything to the actor, which answers it (#{accept})",
         %{owner: owner, group: group, actor_id: group_actor_id} do
      for {path, actor_id} <- [
            {"/&#{group.character.username}", group_actor_id},
            {"/@#{owner.character.username}", URIs.canonical_url(owner, preload_if_needed: true)}
          ] do
        from_page =
          build_conn() |> put_req_header("accept", unquote(accept)) |> get(path)

        assert redirected_to(from_page) == actor_id

        answer =
          build_conn()
          |> put_req_header("accept", unquote(accept))
          |> get(URI.parse(actor_id).path)

        assert json_response(answer, 200)["id"] == actor_id
      end
    end
  end

  test "a browser opening the actor id is still sent to the page", %{actor_id: actor_id} do
    conn =
      build_conn()
      |> put_req_header(
        "accept",
        "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
      )
      |> get(URI.parse(actor_id).path)

    refute redirected_to(conn) == actor_id
  end

  if !Bonfire.Common.Extend.extension_enabled?(:bonfire_ui_groups),
    do: @tag(skip: "opens `/group/`, which needs `bonfire_ui_groups`")

  test "a mirrored group's page goes to its id on its own server", %{group: group} do
    assert {:ok, _} =
             Bonfire.Federate.ActivityPub.Peered.save_canonical_uri(
               group,
               "https://elsewhere.local/c/mirrored"
             )

    assert redirect_of("/group/#{group.id}") == "https://elsewhere.local/c/mirrored"
  end

  # NOTE: keep the logged phrase out of the test name, as the suite logs each test's name and `capture_log` would match it
  test "a page that names no object is refused as not acceptable, with no redirect and no warning about an unclassified object" do
    account = fake_account!()
    me = fake_user!(account)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        conn =
          conn(user: me, account: account)
          |> put_req_header("accept", "application/activity+json")
          |> get("/settings")

        assert conn.status == 406
        assert conn.halted
      end)

    refute log =~ "object could not be " <> "classified"
  end

  describe "an ActivityPub request for an HTML page that is no object" do
    for accept <- [
          "application/activity+json",
          ~s(application/ld+json; profile="https://www.w3.org/ns/activitystreams")
        ] do
      test "gets 406, not a login redirect, for a page behind login (#{accept})" do
        conn =
          build_conn()
          |> put_req_header("accept", unquote(accept))
          |> get("/settings")

        assert conn.status == 406
        refute redirected_to_login?(conn)
      end

      test "gets 406 for a public page (#{accept})" do
        conn =
          build_conn()
          |> put_req_header("accept", unquote(accept))
          |> get("/about")

        assert conn.status == 406
      end
    end

    test "still goes to the object's id when the page names one" do
      post =
        Bonfire.Posts.Fake.fake_post!(fake_user!(), "public", %{post_content: %{html_body: "hi"}})

      assert redirect_of("/discussion/#{post.id}") =~ "/pub/objects/#{post.id}"
    end

    test "is not touched when the client prefers HTML" do
      html_accept =
        "text/html,application/xhtml+xml,application/xml;q=0.9,application/activity+json;q=0.8"

      assert build_conn()
             |> put_req_header("accept", html_accept)
             |> get("/about")
             |> html_response(200)

      conn = build_conn() |> put_req_header("accept", html_accept) |> get("/settings")
      assert redirected_to_login?(conn)
    end
  end

  defp redirected_to_login?(conn) do
    conn.status in [301, 302, 303] and
      Plug.Conn.get_resp_header(conn, "location") |> List.first() |> to_string() =~ "/login"
  end
end
