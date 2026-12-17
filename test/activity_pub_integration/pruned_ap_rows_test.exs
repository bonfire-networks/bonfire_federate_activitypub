defmodule Bonfire.Federate.ActivityPub.PrunedApRowsTest do
  @moduledoc """
  Once `ActivityPub.Pruner` has deleted the ActivityPub rows of a remote post that Bonfire holds, Bonfire still finds the post's AP id from its own copy (its `Peered` canonical URI).
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :federation

  import Tesla.Mock

  alias Bonfire.Federate.ActivityPub.AdapterUtils
  alias ActivityPub.Federator.Transformer

  @author "https://mocked.local/users/karen"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    post_id = "#{@author}/statuses/pruned-#{System.unique_integer([:positive])}"

    mock(fn
      %{method: :get, url: @author} -> json(Simulate.actor_json(@author))
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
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

    %{post_id: post_id, post: load_post(pointer_id)}
  end

  # as callers pass it: loaded, with its `peered` (which says whether it is remote, and its URI)
  defp load_post(pointer_id) do
    {:ok, post} = Bonfire.Posts.read(pointer_id, skip_boundary_check: true)
    Bonfire.Common.Repo.maybe_preload(post, :peered)
  end

  describe "get_object_ap_id/1" do
    test "finds the AP id of a remote post while its AP row is held", ctx do
      assert AdapterUtils.get_object_ap_id(ctx.post) == ctx.post_id
    end

    test "finds the AP id of a remote post after its AP row was pruned", ctx do
      prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

      assert AdapterUtils.get_object_ap_id(ctx.post) == ctx.post_id
    end

    test "finds the AP id of a remote post after its AP row was pruned, when its `peered` is not loaded",
         ctx do
      prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

      assert AdapterUtils.get_object_ap_id(
               Map.put(ctx.post, :peered, %Ecto.Association.NotLoaded{})
             ) ==
               ctx.post_id
    end

    # nil can come from a struct that was never preloaded, so it is not taken to mean "local"
    test "finds the AP id of a remote post after its AP row was pruned, when its `peered` is nil",
         ctx do
      prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

      assert AdapterUtils.get_object_ap_id(Map.put(ctx.post, :peered, nil)) == ctx.post_id
    end

    # a `character` key is stitched onto many schemas, so it is not taken to mean "character"
    test "does not look a post up as an actor because it has a `character` key", ctx do
      prune_ap_rows!([ctx.post_id, ctx.post_id <> "/activity"])

      post =
        ctx.post
        |> Map.put(:character, nil)
        |> Map.put(:peered, %Ecto.Association.NotLoaded{})

      assert AdapterUtils.get_object_ap_id(post) == ctx.post_id
    end

    test "finds the AP id of a local user, through its AP actor" do
      user = fake_user!()
      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: user.id)

      assert AdapterUtils.get_object_ap_id(user) == actor.ap_id
    end
  end
end
