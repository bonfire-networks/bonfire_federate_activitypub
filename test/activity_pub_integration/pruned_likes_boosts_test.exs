defmodule Bonfire.Federate.ActivityPub.PrunedLikesBoostsTest do
  @moduledoc """
  A remote post we hold keeps being liked and boosted after `ActivityPub.Pruner` deleted its rows in the ActivityPub tables (the post and the activity that made it): a remote actor's `Undo` of their like or boost still takes it back, and a local user's like, boost, unlike and unboost of it still federate.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :federation

  import Tesla.Mock

  alias ActivityPub.Federator.Transformer
  alias Bonfire.Social.{Boosts, Likes}

  @author "https://mocked.local/users/karen"
  @fan "https://mocked.local/users/kip"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    post_id = "#{@author}/statuses/pruned-#{System.unique_integer([:positive])}"

    mock(fn
      %{method: :get, url: @author} ->
        json(Simulate.actor_json(@author))

      %{method: :get, url: @fan} ->
        json(Simulate.actor_json(@fan))

      %{method: :get, url: ^post_id} ->
        json(%{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => post_id,
          "type" => "Note",
          "attributedTo" => @author,
          "content" => "a remote post",
          "to" => [@public]
        })

      %{method: :post} ->
        %Tesla.Env{status: 202, body: ""}

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    assert {:ok, %{pointer: %{id: pointer_id}}} =
             Transformer.handle_incoming(%{
               "type" => "Create",
               "id" => post_id <> "/activity",
               "actor" => @author,
               "to" => [@public],
               "object" => %{
                 "id" => post_id,
                 "type" => "Note",
                 "attributedTo" => @author,
                 "content" => "a remote post",
                 "to" => [@public]
               }
             })

    {:ok, post} = Bonfire.Posts.read(pointer_id, skip_boundary_check: true)
    assert {:ok, ap_post} = ActivityPub.Object.get_cached(ap_id: post_id)

    %{post_id: post_id, post: post, ap_post: ap_post}
  end

  defp prune!(post_id), do: prune_ap_rows!([post_id, post_id <> "/activity"])

  defp remote_fan do
    {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @fan)
    {:ok, fan} = Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_and_create_by_uri(@fan)
    {actor, fan}
  end

  defp queued_activities do
    Oban.Testing.all_enqueued(repo(), worker: ActivityPub.Federator.Workers.PublisherWorker)
    |> Enum.flat_map(fn %{args: %{"activity_id" => id}} ->
      case ActivityPub.Object.get_cached(id: id) do
        {:ok, %{data: data}} -> [data]
        _ -> []
      end
    end)
  end

  # the AP ids of the activities of this type, about this object, that went to the outgoing queue
  defp queued(type, object_id) do
    for %{"type" => ^type, "id" => id} = data <- queued_activities(),
        ActivityPub.Object.get_ap_id(data["object"]) == object_id,
        do: id
  end

  defp queued_undo_of?(like_or_announce_ids),
    do:
      Enum.any?(
        queued_activities(),
        &(&1["type"] == "Undo" and
            ActivityPub.Object.get_ap_id(&1["object"]) in like_or_announce_ids)
      )

  describe "an incoming Undo of a like" do
    for pruned? <- [false, true] do
      test "takes the like back (post's AP rows pruned: #{pruned?})", ctx do
        {actor, fan} = remote_fan()
        {:ok, ap_like} = ActivityPub.like(%{actor: actor, object: ctx.ap_post})
        assert {:ok, _} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(ap_like)
        assert Likes.liked?(fan, ctx.post), "control: the like arrived"

        {:ok, ap_undo} = ActivityPub.unlike(%{actor: actor, object: ctx.ap_post})
        if unquote(pruned?), do: prune!(ctx.post_id)

        Bonfire.Federate.ActivityPub.Incoming.receive_activity(ap_undo)

        refute Likes.liked?(fan, ctx.post)
      end
    end
  end

  describe "an incoming Undo of a boost" do
    for pruned? <- [false, true] do
      test "takes the boost back (post's AP rows pruned: #{pruned?})", ctx do
        {actor, fan} = remote_fan()
        {:ok, ap_boost} = ActivityPub.announce(%{actor: actor, object: ctx.ap_post})
        assert {:ok, _} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(ap_boost)
        assert Boosts.boosted?(fan, ctx.post), "control: the boost arrived"

        {:ok, ap_undo} = ActivityPub.unannounce(%{actor: actor, object: ctx.ap_post})
        if unquote(pruned?), do: prune!(ctx.post_id)

        Bonfire.Federate.ActivityPub.Incoming.receive_activity(ap_undo)

        refute Boosts.boosted?(fan, ctx.post)
      end
    end
  end

  describe "a local like" do
    for pruned? <- [false, true] do
      test "of a remote post federates a Like (post's AP rows pruned: #{pruned?})", ctx do
        me = fake_user!()
        if unquote(pruned?), do: prune!(ctx.post_id)

        assert {:ok, _} = Likes.like(me, ctx.post)

        assert queued("Like", ctx.post_id) != []
      end

      test "taken back federates an Undo (post's AP rows pruned: #{pruned?})", ctx do
        me = fake_user!()
        assert {:ok, _} = Likes.like(me, ctx.post)
        assert [_ | _] = liked_ids = queued("Like", ctx.post_id), "control: the like federated"
        if unquote(pruned?), do: prune!(ctx.post_id)

        assert {:ok, _} = Likes.unlike(me, ctx.post)

        assert queued_undo_of?(liked_ids)
      end
    end
  end

  describe "a local boost" do
    for pruned? <- [false, true] do
      test "of a remote post federates an Announce (post's AP rows pruned: #{pruned?})", ctx do
        me = fake_user!()
        if unquote(pruned?), do: prune!(ctx.post_id)

        assert {:ok, _} = Boosts.boost(me, ctx.post)

        assert queued("Announce", ctx.post_id) != []
      end

      test "taken back federates an Undo (post's AP rows pruned: #{pruned?})", ctx do
        me = fake_user!()
        assert {:ok, _} = Boosts.boost(me, ctx.post)

        assert [_ | _] = boosted_ids = queued("Announce", ctx.post_id),
               "control: the boost federated"

        if unquote(pruned?), do: prune!(ctx.post_id)

        assert {:ok, _} = Boosts.unboost(me, ctx.post)

        assert queued_undo_of?(boosted_ids)
      end
    end
  end
end
