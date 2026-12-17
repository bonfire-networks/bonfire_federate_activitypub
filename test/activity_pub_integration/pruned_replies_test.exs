defmodule Bonfire.Federate.ActivityPub.PrunedRepliesTest do
  @moduledoc """
  Replies to a remote post whose rows in the ActivityPub tables were pruned (`ActivityPub.Pruner`), while Bonfire still holds the post and its `Peered` canonical URI. Each flow is run with the rows held first, as the control, and then with them pruned.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :federation

  import Tesla.Mock

  alias ActivityPub.Federator.Transformer
  alias Bonfire.Federate.ActivityPub.AdapterUtils
  alias Bonfire.Federate.ActivityPub.Outgoing
  alias Bonfire.Federate.ActivityPub.Simulate, as: APSimulate

  @author "https://mocked.local/users/karen"
  @replier "https://other.local/users/rita"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    mock_global(fn
      %{method: :get, url: @author} -> json(APSimulate.actor_json(@author, "karen"))
      %{method: :get, url: @replier} -> json(APSimulate.actor_json(@replier, "rita"))
      %{method: :post} -> %Tesla.Env{status: 202, body: ""}
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)

    :ok
  end

  defp prune!(ap_id), do: prune_ap_rows!([ap_id, ap_id <> "/activity"])

  # a remote post received as the inbox does, optionally addressed to a group too
  defp receive_remote_post(extra \\ %{}) do
    post_id = "#{@author}/statuses/parent-#{System.unique_integer([:positive])}"

    note =
      Map.merge(
        %{
          "id" => post_id,
          "type" => "Note",
          "attributedTo" => @author,
          "content" => "<p>a remote post</p>",
          "to" => [@public]
        },
        extra
      )

    assert {:ok, %{pointer: %{id: pointer_id}}} =
             Transformer.handle_incoming(%{
               "type" => "Create",
               "id" => post_id <> "/activity",
               "actor" => @author,
               "to" => note["to"],
               "object" => note
             })

    assert {:ok, _} = Bonfire.Posts.read(pointer_id, skip_boundary_check: true)
    %{ap_id: post_id, pointer_id: pointer_id}
  end

  describe "a local reply to a remote post" do
    defp local_reply(parent) do
      me = fake_user!()

      assert {:ok, reply} =
               Bonfire.Posts.publish(
                 current_user: me,
                 post_attrs: %{
                   reply_to_id: parent.pointer_id,
                   post_content: %{html_body: "<p>a local reply</p>"}
                 },
                 boundary: "public"
               )

      reply
    end

    defp outgoing_object(reply) do
      assert {:ok, _} = Outgoing.push_now!(reply)
      assert {:ok, %{data: data}} = ActivityPub.Object.get_cached(pointer: reply)
      data
    end

    test "federates with inReplyTo and context while the parent's rows are held" do
      parent = receive_remote_post()

      data = outgoing_object(local_reply(parent))

      assert data["inReplyTo"] == parent.ap_id
      assert data["context"] == parent.ap_id
    end

    test "federates with inReplyTo and context after the parent's rows were pruned" do
      parent = receive_remote_post()
      prune!(parent.ap_id)

      data = outgoing_object(local_reply(parent))

      assert data["inReplyTo"] == parent.ap_id
      assert data["context"] == parent.ap_id
    end
  end

  describe "a remote reply to a remote post in one of our groups" do
    setup do
      creator = fake_user!()
      group = Bonfire.Classify.Simulate.fake_group!(creator)

      assert :ok =
               Bonfire.Classify.Boundaries.replace(group, creator, %{
                 membership: "open",
                 visibility: "global",
                 participation: "anyone",
                 default_content_visibility: "public"
               })

      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: group)

      parent =
        receive_remote_post(%{
          "to" => [@public, actor.ap_id],
          "audience" => actor.ap_id
        })

      %{group: group, parent: parent}
    end

    # as Mastodon sends it: a plain reply with no `audience`
    defp receive_reply(parent) do
      reply_id = "#{@replier}/statuses/reply-#{System.unique_integer([:positive])}"

      assert {:ok, _} =
               Transformer.handle_incoming(%{
                 "type" => "Create",
                 "id" => reply_id <> "/activity",
                 "actor" => @replier,
                 "to" => [@public],
                 "object" => %{
                   "id" => reply_id,
                   "type" => "Note",
                   "attributedTo" => @replier,
                   "content" => "<p>a remote reply</p>",
                   "inReplyTo" => parent.ap_id,
                   "to" => [@public]
                 }
               })

      assert {:ok, %{pointer_id: pointer_id}} = ActivityPub.Object.get_cached(ap_id: reply_id)
      assert {:ok, reply} = Bonfire.Posts.read(pointer_id, skip_boundary_check: true)
      Bonfire.Common.Repo.maybe_preload(reply, :replied)
    end

    defp assert_threaded_in_group(reply, parent, group) do
      assert reply.replied.reply_to_id == parent.pointer_id
      assert reply.replied.thread_id == parent.pointer_id

      assert {:ok, _, %{id: group_id}} =
               Bonfire.Classify.Categories.group_of_object(reply.id)

      assert group_id == uid(group)
    end

    defp one_copy_of!(parent) do
      assert AdapterUtils.pointer_id_from_ap_object(parent.ap_id) == parent.pointer_id
    end

    test "is threaded under the parent and in the group while the parent's rows are held",
         %{group: group, parent: parent} do
      assert {:ok, _, %{id: _}} = Bonfire.Classify.Categories.group_of_object(parent.pointer_id)

      reply = receive_reply(parent)

      assert_threaded_in_group(reply, parent, group)
      one_copy_of!(parent)
    end

    test "is threaded under the parent and in the group after the parent's rows were pruned",
         %{group: group, parent: parent} do
      prune!(parent.ap_id)

      reply = receive_reply(parent)

      assert_threaded_in_group(reply, parent, group)
      one_copy_of!(parent)
    end
  end

  describe "a private remote reply, mentioning a local user, to a remote public post" do
    setup do
      %{me: fake_user!(), parent: receive_remote_post(%{"name" => "A topic"})}
    end

    defp receive_private_reply(parent, me, note_extra \\ %{}) do
      {:ok, %{ap_id: me_ap_id}} = ActivityPub.Actor.get_cached(pointer: me)
      reply_id = "#{@replier}/statuses/private-#{System.unique_integer([:positive])}"

      assert {:ok, _} =
               Transformer.handle_incoming(%{
                 "type" => "Create",
                 "id" => reply_id <> "/activity",
                 "actor" => @replier,
                 "to" => [me_ap_id],
                 "object" =>
                   Map.merge(
                     %{
                       "id" => reply_id,
                       "type" => "Note",
                       "attributedTo" => @replier,
                       "content" => "<p>a private reply</p>",
                       "inReplyTo" => parent.ap_id,
                       "to" => [me_ap_id],
                       "tag" => [%{"type" => "Mention", "href" => me_ap_id, "name" => "@me"}]
                     },
                     note_extra
                   )
               })

      assert {:ok, %{pointer_id: pointer_id}} = ActivityPub.Object.get_cached(ap_id: reply_id)
      pointer_id
    end

    defp assert_a_reply_not_a_message(reply_id, parent) do
      assert {:ok, reply} = Bonfire.Common.Needles.get(reply_id, skip_boundary_check: true)

      assert Bonfire.Common.Types.object_type(reply) == Bonfire.Data.Social.Post,
             "a reply to a post is a post, not a direct message"

      reply = Bonfire.Common.Repo.maybe_preload(reply, [:replied, :post_content])
      assert reply.replied.reply_to_id == parent.pointer_id
      reply
    end

    test "is a reply in the thread while the parent's rows are held", %{me: me, parent: parent} do
      reply_id = receive_private_reply(parent, me)

      assert_a_reply_not_a_message(reply_id, parent)
    end

    test "is a reply in the thread after the parent's rows were pruned", %{me: me, parent: parent} do
      prune!(parent.ap_id)

      reply_id = receive_private_reply(parent, me)

      assert_a_reply_not_a_message(reply_id, parent)
    end

    test "drops a title repeating the parent's, while the parent's rows are held", %{
      me: me,
      parent: parent
    } do
      reply_id = receive_private_reply(parent, me, %{"name" => "A topic"})

      reply = assert_a_reply_not_a_message(reply_id, parent)
      assert is_nil(reply.post_content.name)
    end

    test "drops a title repeating the parent's, after the parent's rows were pruned", %{
      me: me,
      parent: parent
    } do
      prune!(parent.ap_id)

      reply_id = receive_private_reply(parent, me, %{"name" => "A topic"})

      reply = assert_a_reply_not_a_message(reply_id, parent)
      assert is_nil(reply.post_content.name)
    end
  end

  describe "a remote reply to a parent we cannot fetch, naming a remote opener as its context" do
    defp receive_reply_in_context(context) do
      missing = "#{@replier}/statuses/missing-#{System.unique_integer([:positive])}"
      reply_id = "#{@replier}/statuses/reply-#{System.unique_integer([:positive])}"

      assert {:ok, _} =
               Transformer.handle_incoming(%{
                 "type" => "Create",
                 "id" => reply_id <> "/activity",
                 "actor" => @replier,
                 "to" => [@public],
                 "object" => %{
                   "id" => reply_id,
                   "type" => "Note",
                   "attributedTo" => @replier,
                   "content" => "<p>a reply</p>",
                   "inReplyTo" => missing,
                   "context" => context,
                   "to" => [@public]
                 }
               })

      assert {:ok, %{pointer_id: pointer_id}} = ActivityPub.Object.get_cached(ap_id: reply_id)
      Bonfire.Common.Repo.get!(Bonfire.Data.Social.Replied, pointer_id)
    end

    defp in_thread_of?(replied, opener_id),
      do: replied.thread_id == opener_id or opener_id in (replied.path || [])

    test "is in the opener's thread while the opener's rows are held" do
      opener = receive_remote_post()

      assert in_thread_of?(receive_reply_in_context(opener.ap_id), opener.pointer_id)
    end

    test "is in the opener's thread after the opener's rows were pruned" do
      opener = receive_remote_post()
      prune!(opener.ap_id)

      assert in_thread_of?(receive_reply_in_context(opener.ap_id), opener.pointer_id)
    end
  end
end
