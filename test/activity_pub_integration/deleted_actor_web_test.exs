defmodule Bonfire.Federate.ActivityPub.DeletedActorWebTest do
  @moduledoc """
  A deleted local actor is served as a `Tombstone` at every URL it was known by.

  A peer that re-fetches a deleted actor learns it is gone from the `Tombstone`, so it can drop its copy. An actor has two live URL forms: `/pub/actors/<username>`, and `/pub/group|person|application/<ULID>` for actors created since the instance's ULID cutoff, which is then the actor's AP id. Both have to answer with the tombstone, or a peer holding the id form keeps a copy of an actor that only answers "not found".
  """
  use Bonfire.Federate.ActivityPub.ConnCase, async: false

  # these tests check what is served for a deleted actor, not who may fetch it (that is `signed_fetch_public_actors_test.exs`), so they fetch unsigned, with signed fetches not required. With them required (the default), a deleted actor is no longer a public one, so an unsigned fetch of it gets 401, not its Tombstone
  setup do
    previous = Application.get_env(:activity_pub, :reject_unsigned)
    Application.put_env(:activity_pub, :reject_unsigned, false)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:activity_pub, :reject_unsigned),
        else: Application.put_env(:activity_pub, :reject_unsigned, previous)
    end)
  end

  @moduletag :federation

  alias Bonfire.Classify.Simulate
  alias Bonfire.Classify.Categories

  # follows the 301 a live actor's non-canonical URL answers with (`maybe_canonical_redirect/2`), as a peer fetching it would
  defp fetch_actor_json(path), do: Jason.decode!(fetch_unsigned(path).resp_body)

  defp fetch_unsigned(path) do
    conn =
      build_conn()
      |> put_req_header("accept", "application/activity+json")
      |> get(path)

    case conn.status do
      301 -> conn |> redirected_to(301) |> URI.parse() |> Map.get(:path) |> fetch_unsigned()
      _ -> conn
    end
  end

  # a deleted actor answers 410 Gone with its Tombstone as the body, in the AP content type
  defp assert_gone_tombstone(path) do
    conn = fetch_unsigned(path)
    assert conn.status == 410, "#{path} answered #{conn.status}, not 410"
    assert [content_type | _] = Plug.Conn.get_resp_header(conn, "content-type")
    assert content_type =~ "application/activity+json"
    assert %{"type" => "Tombstone"} = Jason.decode!(conn.resp_body)
  end

  # a live actor answers 200
  defp assert_served_live(path, type) do
    conn = fetch_unsigned(path)
    assert conn.status == 200, "#{path} answered #{conn.status}, not 200"
    assert %{"type" => ^type} = Jason.decode!(conn.resp_body)
  end

  defp federated_group!(creator) do
    Simulate.fake_group!(creator, %{
      membership: "open",
      visibility: "global",
      participation: "anyone",
      default_content_visibility: "public"
    })
  end

  # archiving is Lemmy's community delete: served as a tombstone until restored, which is also what lets a peer verify the `Delete` it is sent (it goes ahead only once the origin stops serving the group)
  test "an archived group is served as a Tombstone by username and by id, and as the group again once unarchived" do
    creator = fake_user!()
    group = federated_group!(creator)

    assert {:ok, %{username: username}} = ActivityPub.Actor.get_cached(pointer: group)

    # control: before archiving the group is served (200)
    assert_served_live("/pub/actors/#{username}", "Group")

    assert {:ok, _} = Categories.soft_delete(group, creator)

    assert_gone_tombstone("/pub/actors/#{username}")

    # an archived group still served as itself never lets a peer verify the Delete that announces it
    assert_gone_tombstone("/pub/group/#{id(group)}")

    assert {:ok, _} = Categories.unarchive(id(group), creator)

    assert_served_live("/pub/actors/#{username}", "Group")

    # the tombstone outlived the archive if the restored group still reads as gone
    assert_served_live("/pub/group/#{id(group)}", "Group")
  end

  test "a deleted user is served as a Tombstone by username and by id" do
    user = fake_user!()

    # the actor exists for AP before it is deleted, as it does for any user a peer has fetched
    assert {:ok, %{username: username}} = ActivityPub.Actor.get_cached(pointer: user)

    # control: before deletion the id URL serves the user (200)
    assert_served_live("/pub/person/#{id(user)}", "Person")

    Oban.Testing.with_testing_mode(:inline, fn ->
      assert {:ok, _} = Bonfire.Me.Users.enqueue_delete(user)
    end)

    # the username URL is what a peer holding the username form fetches
    assert_gone_tombstone("/pub/actors/#{username}")

    # holds only if a deleted user keeps its pointer row, as a deleted group does: today the row is deleted, which sets the tombstone's `pointer_id` to null, so the id URL finds the tombstone by its AP id instead
    # user_id = id(user)
    # assert {:ok, %{data: %{"type" => "Tombstone"}, pointer_id: ^user_id}} =
    #          ActivityPub.Object.get_uncached(ap_id: ap_id),
    #        "the tombstone is not linked to the user's id"

    # the id URL is the actor's AP id for actors created since the ULID cutoff: a peer holding it never learns the user is gone unless it answers
    assert_gone_tombstone("/pub/person/#{id(user)}")
  end

  test "a deleted group is served as a Tombstone by username and by id" do
    creator = fake_user!()
    group = federated_group!(creator)

    # the actor exists for AP before it is deleted, as it does for any group a peer has fetched
    assert {:ok, %{username: username}} = ActivityPub.Actor.get_cached(pointer: group)

    # control: before deletion the id URL serves the group (200)
    assert_served_live("/pub/group/#{id(group)}", "Group")

    assert {:ok, _} = Categories.hard_delete(group, current_user: creator)

    assert_gone_tombstone("/pub/actors/#{username}")

    # the id URL is the actor's AP id for actors created since the ULID cutoff
    assert_gone_tombstone("/pub/group/#{id(group)}")
  end

  # With signed fetches required except for public actors (the default), a deleted actor's Tombstone is served unsigned too, as its public profile was, so a server that doesn't sign its fetches (eg. Lemmy before 1.0) learns it is gone. Only the Tombstone: a deleted post still needs a signature.
  describe "with signed fetches required except for public actors (the default)" do
    setup do
      Application.put_env(:activity_pub, :reject_unsigned, true)
      :ok
    end

    test "control: an unsigned fetch of a live public actor gets it" do
      user = fake_user!()
      assert {:ok, %{username: username}} = ActivityPub.Actor.get_cached(pointer: user)

      conn = fetch_unsigned("/pub/actors/#{username}")
      assert conn.status == 200
      assert %{"type" => "Person"} = Jason.decode!(conn.resp_body)
    end

    test "an unsigned fetch of a deleted user gets its Tombstone, by username and by id" do
      user = fake_user!()
      assert {:ok, %{username: username}} = ActivityPub.Actor.get_cached(pointer: user)

      Oban.Testing.with_testing_mode(:inline, fn ->
        assert {:ok, _} = Bonfire.Me.Users.enqueue_delete(user)
      end)

      for path <- ["/pub/actors/#{username}", "/pub/person/#{id(user)}"],
          do: assert_gone_tombstone(path)
    end

    test "an unsigned fetch of a deleted group gets its Tombstone, by username and by id" do
      creator = fake_user!()
      group = federated_group!(creator)
      assert {:ok, %{username: username}} = ActivityPub.Actor.get_cached(pointer: group)

      assert {:ok, _} = Categories.hard_delete(group, current_user: creator)

      for path <- ["/pub/actors/#{username}", "/pub/group/#{id(group)}"],
          do: assert_gone_tombstone(path)
    end

    test "an unsigned fetch of an archived group gets its Tombstone, by username and by id" do
      creator = fake_user!()
      group = federated_group!(creator)
      assert {:ok, %{username: username}} = ActivityPub.Actor.get_cached(pointer: group)

      assert {:ok, _} = Categories.soft_delete(group, creator)

      for path <- ["/pub/actors/#{username}", "/pub/group/#{id(group)}"],
          do: assert_gone_tombstone(path)
    end

    test "an unsigned fetch of a deleted post is still refused" do
      author = fake_user!()

      {:ok, post} =
        Bonfire.Posts.publish(
          current_user: author,
          post_attrs: %{post_content: %{html_body: "soon gone"}},
          boundary: "public"
        )

      assert {:ok, _} = Bonfire.Social.Objects.delete(post, current_user: author)

      # control: with signed fetches not required, the post's URL serves its Tombstone, so the refusal below is the signature's
      Application.put_env(:activity_pub, :reject_unsigned, false)
      assert %{"type" => "Tombstone"} = fetch_actor_json("/pub/objects/#{id(post)}")

      Application.put_env(:activity_pub, :reject_unsigned, true)
      assert fetch_unsigned("/pub/objects/#{id(post)}").status == 401
    end
  end
end
