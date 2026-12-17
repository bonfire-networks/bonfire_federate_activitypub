defmodule Bonfire.Federate.ActivityPub.PrunedRefetchUndoRoutingTest do
  @moduledoc """
  What `ActivityPub.Pruner` deleting the `ap_object` rows of remote objects that Bonfire already holds does to incoming federation:

  - fetching a pruned remote post again makes a new `ap_object` row, which has to be tied to the Bonfire post we already hold (no second post, and a `pointer_id` that every lookup keyed on it can use);
  - an incoming `Undo` of a `Like`, `Announce` or `Follow` still reaches its handler when the rows of the undone activity, of its object, or of both, were pruned.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :federation

  import Tesla.Mock

  alias ActivityPub.Federator.Transformer
  alias Bonfire.Federate.ActivityPub.AdapterUtils
  alias Bonfire.Federate.ActivityPub.Incoming

  @author "https://mocked.local/users/karen"
  @actor "https://mocked.local/users/kip"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    n = System.unique_integer([:positive])
    post_id = "#{@author}/statuses/refetch-#{n}"

    serve_origin(post_id)

    assert {:ok, _} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @actor)

    assert {:ok, %{pointer: %{id: pointer_id}}} =
             Transformer.handle_incoming(%{
               "type" => "Create",
               "id" => post_id <> "/activity",
               "actor" => @author,
               "to" => [@public],
               "object" => note(post_id)
             })

    %{n: n, post_id: post_id, pointer_id: pointer_id}
  end

  defp note(post_id) do
    %{
      "id" => post_id,
      "type" => "Note",
      "attributedTo" => @author,
      "content" => "a remote post",
      "to" => [@public]
    }
  end

  defp serve_origin(post_id) do
    mock(fn
      %{method: :get, url: @author} ->
        json(Simulate.actor_json(@author))

      %{method: :get, url: @actor} ->
        json(Simulate.actor_json(@actor))

      %{method: :get, url: ^post_id} ->
        json(Map.put(note(post_id), "@context", "https://www.w3.org/ns/activitystreams"))

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)
  end

  defp post_pointer_id(ap_id) do
    {:ok, row} = ActivityPub.Object.get_cached(ap_id: ap_id)
    row.pointer_id
  end

  describe "fetching again a remote post that Bonfire holds" do
    test "control: while its row is held, the fetch finds the same post", ctx do
      assert post_pointer_id(ctx.post_id) == ctx.pointer_id, "control: the row is linked"

      assert {:ok, _} = ActivityPub.Federator.Fetcher.fetch_object_from_id(ctx.post_id)

      assert post_pointer_id(ctx.post_id) == ctx.pointer_id
    end

    test "after its row was pruned, the fetch finds the same post, and the new row is linked to it",
         ctx do
      prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

      assert {:ok, _} = ActivityPub.Federator.Fetcher.fetch_object_from_id(ctx.post_id)

      assert {:ok, row} = ActivityPub.Object.get_cached(ap_id: ctx.post_id)

      assert row.pointer_id == ctx.pointer_id,
             "the new ap_object row was left without its pointer_id: #{inspect(row.pointer_id)}"

      assert AdapterUtils.pointer_id_from_ap_object(row) == ctx.pointer_id
    end
  end

  # The `Undo` is built as the receiver worker holds it once the transformer is past (embedding the undone activity, so it needs no fetch of an activity that was pruned), then handed to `Incoming`: what is tested is that it reaches its handler, which takes the like, boost or follow back, with the rows gone.
  describe "an Undo, routed to its handler after the pruner ran" do
    setup do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @actor)
      {:ok, character} = AdapterUtils.get_or_fetch_and_create_by_uri(@actor)
      %{actor: actor, character: character}
    end

    for pruned? <- [false, true] do
      test "Undo{Like} reaches Likes (rows pruned: #{pruned?})", ctx do
        {:ok, ap_post} = ActivityPub.Object.get_cached(ap_id: ctx.post_id)
        {:ok, ap_like} = ActivityPub.like(%{actor: ctx.actor, object: ap_post})
        assert {:ok, _} = Incoming.receive_activity(ap_like)

        assert Bonfire.Social.Likes.liked?(ctx.character, ctx.pointer_id),
               "control: the Like landed"

        {:ok, ap_undo} = ActivityPub.unlike(%{actor: ctx.actor, object: ap_post})
        if unquote(pruned?), do: prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

        assert {:ok, _} = Incoming.receive_activity(ap_undo)

        refute Bonfire.Social.Likes.liked?(ctx.character, ctx.pointer_id)
      end

      test "Undo{Announce} reaches Boosts (rows pruned: #{pruned?})", ctx do
        {:ok, ap_post} = ActivityPub.Object.get_cached(ap_id: ctx.post_id)
        {:ok, ap_boost} = ActivityPub.announce(%{actor: ctx.actor, object: ap_post})
        assert {:ok, _} = Incoming.receive_activity(ap_boost)

        assert Bonfire.Social.Boosts.boosted?(ctx.character, ctx.pointer_id),
               "control: the Announce landed"

        {:ok, ap_undo} = ActivityPub.unannounce(%{actor: ctx.actor, object: ap_post})
        if unquote(pruned?), do: prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

        assert {:ok, _} = Incoming.receive_activity(ap_undo)

        refute Bonfire.Social.Boosts.boosted?(ctx.character, ctx.pointer_id)
      end

      test "Undo{Follow} reaches Follows (rows pruned: #{pruned?})", ctx do
        local = fake_user!()
        {:ok, local_actor} = ActivityPub.Actor.get_cached(pointer: local)
        follow_id = "#{@actor}/follows/#{ctx.n}"

        assert {:ok, _} =
                 Transformer.handle_incoming(%{
                   "type" => "Follow",
                   "id" => follow_id,
                   "actor" => @actor,
                   "to" => [local_actor.ap_id],
                   "object" => local_actor.ap_id
                 })

        follows? = fn ->
          Bonfire.Social.Graph.Follows.following?(ctx.character, local) or
            Bonfire.Social.Graph.Follows.requested?(ctx.character, local)
        end

        assert follows?.(), "control: the Follow landed"

        {:ok, ap_undo} = ActivityPub.unfollow(%{actor: ctx.actor, object: local_actor})
        if unquote(pruned?), do: prune_ap_rows!([follow_id])

        assert {:ok, _} = Incoming.receive_activity(ap_undo)

        refute follows?.()
      end
    end
  end

  # routed by the type of what the undone `Join` was of (`Incoming`'s `undone_object_key/2`), which is our own group, as an `Undo` reaches us about what we host: so its row is not one the pruner deletes, and the pruned `Join` is embedded in the `Undo`
  describe "an Undo of a Join of one of our groups" do
    for pruned? <- [false, true] do
      test "removes the member (rows pruned: #{pruned?})", ctx do
        creator = fake_user!()
        group = Bonfire.Classify.Simulate.fake_group!(creator)

        assert :ok =
                 Bonfire.Classify.Boundaries.replace(group, creator, %{
                   membership: "open",
                   visibility: "global",
                   participation: "anyone",
                   default_content_visibility: "public"
                 })

        {:ok, group_actor} = ActivityPub.Actor.get_cached(pointer: group)

        join = %{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "type" => "Join",
          "id" => "#{@actor}/joins/#{ctx.n}",
          "actor" => @actor,
          "object" => group_actor.ap_id,
          "to" => [group_actor.ap_id]
        }

        assert {:ok, _} = Transformer.handle_incoming(join)
        {:ok, member} = AdapterUtils.get_or_fetch_and_create_by_uri(@actor)

        assert Bonfire.Classify.Categories.member?(member, group), "control: the Join landed"

        if unquote(pruned?), do: prune_ap_rows!([join["id"]])

        assert {:ok, _} =
                 Transformer.handle_incoming(%{
                   "@context" => "https://www.w3.org/ns/activitystreams",
                   "type" => "Undo",
                   "id" => join["id"] <> "/undo",
                   "actor" => @actor,
                   "object" => join,
                   "to" => join["to"]
                 })

        refute Bonfire.Classify.Categories.member?(member, group)
      end
    end
  end
end
