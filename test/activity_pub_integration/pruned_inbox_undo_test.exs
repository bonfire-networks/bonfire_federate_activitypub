defmodule Bonfire.Federate.ActivityPub.PrunedInboxUndoTest do
  @moduledoc """
  A remote `Undo` of a `Follow`, `Like` or `Announce` whose rows in the ActivityPub tables were pruned (`ActivityPub.Pruner` deletes remote objects after a retention period, while Bonfire keeps its own follows, likes and boosts) still takes the follow, like or boost back.

  The `Undo` is handed to the receiver worker as the inbox does once the signature held (`signed_by`). An `Undo` is only applied for the actor that signed it: one that names somebody else's activity removes nothing.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :federation

  import Tesla.Mock

  alias ActivityPub.Federator.Transformer
  alias ActivityPub.Federator.Worker.ReceiverHelpers
  alias Bonfire.Me.Users
  alias Bonfire.Posts
  alias Bonfire.Social.Boosts
  alias Bonfire.Social.Graph.Follows
  alias Bonfire.Social.Likes

  @karen "https://mocked.local/users/karen"
  @kip "https://mocked.local/users/kip"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    mock(fn
      %{method: :get, url: @karen} -> json(Simulate.actor_json(@karen))
      %{method: :get, url: @kip} -> json(Simulate.actor_json(@kip))
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)

    assert {:ok, _} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @karen)
    assert {:ok, _} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @kip)

    {:ok, karen} = Users.by_ap_id(@karen)
    {:ok, kip} = Users.by_ap_id(@kip)

    %{karen: karen, kip: kip}
  end

  defp uniq, do: System.unique_integer([:positive])

  # a remote post by karen, held here
  defp remote_post! do
    post_id = "#{@karen}/statuses/undo-#{uniq()}"

    assert {:ok, %{pointer: %{id: pointer_id}}} =
             Transformer.handle_incoming(%{
               "type" => "Create",
               "id" => post_id <> "/activity",
               "actor" => @karen,
               "to" => [@public],
               "object" => %{
                 "id" => post_id,
                 "type" => "Note",
                 "attributedTo" => @karen,
                 "content" => "a remote post",
                 "to" => [@public]
               }
             })

    {:ok, post} = Posts.read(pointer_id, skip_boundary_check: true)

    # the origin serves it, as it would while it is up
    mock(fn
      %{method: :get, url: @karen} ->
        json(Simulate.actor_json(@karen))

      %{method: :get, url: @kip} ->
        json(Simulate.actor_json(@kip))

      %{method: :get, url: ^post_id} ->
        json(%{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => post_id,
          "type" => "Note",
          "attributedTo" => @karen,
          "content" => "a remote post",
          "to" => [@public]
        })

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    %{post_id: post_id, post: post}
  end

  # the `Undo`, signed (as the receiver worker is told it was verified) by `signer`
  defp deliver(signer, doc) do
    ReceiverHelpers.perform(
      %Oban.Job{
        args: %{
          "op" => "incoming_ap_doc",
          "params" => doc,
          "signed_by" => signer,
          "repo" => ActivityPub.Utils.repo()
        }
      },
      :verified
    )
  end

  defp undo_doc(actor, undone) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{actor}/undos/#{uniq()}",
      "type" => "Undo",
      "actor" => actor,
      "to" => [@public],
      "object" => undone
    }
  end

  # the post's origin is gone: it answers `status` (404 or 410) for the post, and still serves the actors
  defp origin_gone!(post_id, status) do
    mock(fn
      %{method: :get, url: @karen} -> json(Simulate.actor_json(@karen))
      %{method: :get, url: @kip} -> json(Simulate.actor_json(@kip))
      %{method: :get, url: ^post_id} -> %Tesla.Env{status: status, body: ""}
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)
  end

  defp follower_listed?(local_user, remote_user) do
    local_user
    |> Follows.list_followers()
    |> inspect(limit: :infinity, printable_limit: :infinity)
    |> String.contains?(id(remote_user))
  end

  describe "Undo of a Follow" do
    setup %{karen: karen} do
      local_user = fake_user!()
      local_url = Bonfire.Me.Characters.character_url(local_user)
      follow_id = "#{@karen}/follows/#{uniq()}"

      follow = %{
        "type" => "Follow",
        "id" => follow_id,
        "actor" => @karen,
        "object" => local_url
      }

      assert {:ok, _} = Transformer.handle_incoming(follow)

      assert Follows.following?(karen, local_user), "control: the Follow was accepted"
      assert follower_listed?(local_user, karen), "control: she is listed as a follower"

      %{local_user: local_user, follow: follow, follow_id: follow_id}
    end

    test "control: the rows are held, so the Undo removes the follow", ctx do
      assert {:ok, _} = ActivityPub.Object.get_cached(ap_id: ctx.follow_id)

      deliver(@karen, undo_doc(@karen, ctx.follow))

      refute Follows.following?(ctx.karen, ctx.local_user)
      refute follower_listed?(ctx.local_user, ctx.karen)
    end

    test "the Follow's row was pruned, and the Undo still removes the follow", ctx do
      prune_ap_rows!([ctx.follow_id])
      assert Follows.following?(ctx.karen, ctx.local_user), "control: the follow outlives its row"

      deliver(@karen, undo_doc(@karen, ctx.follow))

      refute Follows.following?(ctx.karen, ctx.local_user),
             "she unfollowed, but stays a follower"

      refute follower_listed?(ctx.local_user, ctx.karen),
             "she would keep receiving the user's posts"
    end

    test "an Undo signed by another actor that names her Follow removes nothing", ctx do
      prune_ap_rows!([ctx.follow_id])

      deliver(@kip, undo_doc(@kip, ctx.follow))

      assert Follows.following?(ctx.karen, ctx.local_user),
             "another actor's Undo removed her follow"
    end

    test "an incoming Follow saves the Peered URI of its edge", ctx do
      edge = Follows.get!(ctx.karen, ctx.local_user, skip_boundary_check: true)

      assert Bonfire.Federate.ActivityPub.AdapterUtils.pointer_id_from_ap_object(ctx.follow_id) ==
               id(edge)
    end

    test "an Undo that names the pruned Follow by its id alone still removes the follow", ctx do
      prune_ap_rows!([ctx.follow_id])
      assert Follows.following?(ctx.karen, ctx.local_user), "control: the follow outlives its row"

      deliver(@karen, undo_doc(@karen, ctx.follow_id))

      refute Follows.following?(ctx.karen, ctx.local_user),
             "she unfollowed, but stays a follower"
    end

    test "an id-only Undo signed by another actor that names her Follow removes nothing", ctx do
      prune_ap_rows!([ctx.follow_id])

      deliver(@kip, undo_doc(@kip, ctx.follow_id))

      assert Follows.following?(ctx.karen, ctx.local_user),
             "another actor's Undo removed her follow"
    end

    # A delivery whose signer is not the `actor` it names never reaches the worker as verified: `ActivityPub.Web.Plugs.MappedSignatureToIdentityPlug` marks it invalid (tested in the fork, "it considers a mapped identity to be invalid when it mismatches a payload"), so what the worker is handed as `signed_by` is always the Undo's actor
  end

  describe "Undo of a Follow of a group we host" do
    setup %{karen: karen} do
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
      follow_id = "#{@karen}/follows/#{uniq()}"

      follow = %{
        "type" => "Follow",
        "id" => follow_id,
        "actor" => @karen,
        "object" => group_actor.ap_id,
        "to" => [group_actor.ap_id]
      }

      assert {:ok, _} = Transformer.handle_incoming(follow)

      assert Follows.following?(karen, group), "control: the Follow was accepted"

      assert Bonfire.Classify.Categories.member?(karen, group),
             "control: the Follow made her a member"

      %{group: group, follow: follow, follow_id: follow_id}
    end

    test "control: the rows are held, so the embedded Undo removes the membership and the follow",
         ctx do
      assert {:ok, _} = ActivityPub.Object.get_cached(ap_id: ctx.follow_id)

      deliver(@karen, undo_doc(@karen, ctx.follow))

      refute Follows.following?(ctx.karen, ctx.group)
      refute Bonfire.Classify.Categories.member?(ctx.karen, ctx.group)
    end

    test "the Follow's row was pruned, and the id-only Undo removes the membership and the follow",
         ctx do
      prune_ap_rows!([ctx.follow_id])

      assert Bonfire.Classify.Categories.member?(ctx.karen, ctx.group),
             "control: the membership outlives its row"

      deliver(@karen, undo_doc(@karen, ctx.follow_id))

      refute Follows.following?(ctx.karen, ctx.group), "she left, but still follows the group"

      refute Bonfire.Classify.Categories.member?(ctx.karen, ctx.group),
             "she left, but stays a member"
    end

    test "an id-only Undo signed by another actor that names her Follow leaves the membership",
         ctx do
      prune_ap_rows!([ctx.follow_id])

      deliver(@kip, undo_doc(@kip, ctx.follow_id))

      assert Follows.following?(ctx.karen, ctx.group)

      assert Bonfire.Classify.Categories.member?(ctx.karen, ctx.group),
             "another actor's Undo removed her membership"
    end
  end

  describe "Undo of a Like" do
    setup %{kip: kip} do
      %{post_id: post_id, post: post} = remote_post!()
      like_id = "#{@kip}/likes/#{uniq()}"

      like = %{
        "type" => "Like",
        "id" => like_id,
        "actor" => @kip,
        "object" => post_id,
        "to" => [@public]
      }

      assert {:ok, _} = Transformer.handle_incoming(like)
      assert Likes.liked?(kip, post), "control: the Like was applied"

      %{post_id: post_id, post: post, like: like, like_id: like_id}
    end

    test "control: the rows are held, so the Undo removes the like", ctx do
      deliver(@kip, undo_doc(@kip, ctx.like))

      refute Likes.liked?(ctx.kip, ctx.post)
    end

    test "the Like's and the post's rows were pruned, and the Undo still removes the like",
         ctx do
      prune_ap_rows!([ctx.like_id, ctx.post_id, ctx.post_id <> "/activity"])
      assert Likes.liked?(ctx.kip, ctx.post), "control: the like outlives its row"

      deliver(@kip, undo_doc(@kip, ctx.like))

      refute Likes.liked?(ctx.kip, ctx.post), "the like stays after its Undo"
    end

    test "an Undo that names the pruned Like by its id alone still removes the like", ctx do
      prune_ap_rows!([ctx.like_id, ctx.post_id, ctx.post_id <> "/activity"])

      # its origin no longer serves the Like either
      mock(fn
        %{method: :get, url: @kip} ->
          json(Simulate.actor_json(@kip))

        %{method: :get, url: @karen} ->
          json(Simulate.actor_json(@karen))

        %{method: :get, url: url} when url == ctx.post_id ->
          json(%{
            "@context" => "https://www.w3.org/ns/activitystreams",
            "id" => ctx.post_id,
            "type" => "Note",
            "attributedTo" => @karen,
            "content" => "a remote post",
            "to" => [@public]
          })

        %{method: :get} ->
          %Tesla.Env{status: 404, body: ""}
      end)

      deliver(@kip, undo_doc(@kip, ctx.like_id))

      refute Likes.liked?(ctx.kip, ctx.post), "the like stays after its Undo"
    end

    test "an incoming Like saves the Peered URI of its edge", ctx do
      edge = Likes.get!(ctx.kip, ctx.post, skip_boundary_check: true)

      assert Bonfire.Federate.ActivityPub.AdapterUtils.pointer_id_from_ap_object(ctx.like_id) ==
               id(edge)
    end

    test "an id-only Undo signed by another actor that names his Like removes nothing", ctx do
      prune_ap_rows!([ctx.like_id, ctx.post_id, ctx.post_id <> "/activity"])

      deliver(@karen, undo_doc(@karen, ctx.like_id))

      assert Likes.liked?(ctx.kip, ctx.post), "another actor's Undo removed his like"
    end

    test "the post's row was pruned and its origin is gone, and the Undo still removes the like",
         ctx do
      prune_ap_rows!([ctx.like_id, ctx.post_id, ctx.post_id <> "/activity"])
      origin_gone!(ctx.post_id, 404)
      assert Likes.liked?(ctx.kip, ctx.post), "control: the like outlives its row"

      deliver(@kip, undo_doc(@kip, ctx.like))

      refute Likes.liked?(ctx.kip, ctx.post), "the like stays after its Undo"
    end

    test "the post's origin is gone, and an Undo signed by another actor that names his Like removes nothing",
         ctx do
      prune_ap_rows!([ctx.like_id, ctx.post_id, ctx.post_id <> "/activity"])
      origin_gone!(ctx.post_id, 404)

      deliver(@karen, undo_doc(@karen, ctx.like))

      assert Likes.liked?(ctx.kip, ctx.post), "another actor's Undo removed his like"
    end

    test "an Undo signed by another actor that names his Like removes nothing", ctx do
      prune_ap_rows!([ctx.like_id, ctx.post_id, ctx.post_id <> "/activity"])

      deliver(@karen, undo_doc(@karen, ctx.like))

      assert Likes.liked?(ctx.kip, ctx.post), "another actor's Undo removed his like"
    end
  end

  describe "Undo of an Announce" do
    setup %{kip: kip} do
      %{post_id: post_id, post: post} = remote_post!()
      announce_id = "#{@kip}/announces/#{uniq()}"

      announce = %{
        "type" => "Announce",
        "id" => announce_id,
        "actor" => @kip,
        "object" => post_id,
        "to" => [@public]
      }

      assert {:ok, _} = Transformer.handle_incoming(announce)
      assert Boosts.boosted?(kip, post), "control: the Announce was applied"

      %{post_id: post_id, post: post, announce: announce, announce_id: announce_id}
    end

    test "control: the rows are held, so the Undo removes the boost", ctx do
      deliver(@kip, undo_doc(@kip, ctx.announce))

      refute Boosts.boosted?(ctx.kip, ctx.post)
    end

    test "the Announce's and the post's rows were pruned, and the Undo still removes the boost",
         ctx do
      prune_ap_rows!([ctx.announce_id, ctx.post_id, ctx.post_id <> "/activity"])
      assert Boosts.boosted?(ctx.kip, ctx.post), "control: the boost outlives its row"

      deliver(@kip, undo_doc(@kip, ctx.announce))

      refute Boosts.boosted?(ctx.kip, ctx.post), "the boost stays after its Undo"
    end

    test "an incoming Announce saves the Peered URI of its edge", ctx do
      edge = Boosts.get!(ctx.kip, ctx.post, skip_boundary_check: true)

      assert Bonfire.Federate.ActivityPub.AdapterUtils.pointer_id_from_ap_object(ctx.announce_id) ==
               id(edge)
    end

    test "an Undo that names the pruned Announce by its id alone still removes the boost", ctx do
      prune_ap_rows!([ctx.announce_id, ctx.post_id, ctx.post_id <> "/activity"])
      assert Boosts.boosted?(ctx.kip, ctx.post), "control: the boost outlives its row"

      deliver(@kip, undo_doc(@kip, ctx.announce_id))

      refute Boosts.boosted?(ctx.kip, ctx.post), "the boost stays after its Undo"
    end

    test "an id-only Undo signed by another actor that names his Announce removes nothing", ctx do
      prune_ap_rows!([ctx.announce_id, ctx.post_id, ctx.post_id <> "/activity"])

      deliver(@karen, undo_doc(@karen, ctx.announce_id))

      assert Boosts.boosted?(ctx.kip, ctx.post), "another actor's Undo removed his boost"
    end

    test "the post's row was pruned and its origin is gone, and the Undo still removes the boost",
         ctx do
      prune_ap_rows!([ctx.announce_id, ctx.post_id, ctx.post_id <> "/activity"])
      origin_gone!(ctx.post_id, 410)
      assert Boosts.boosted?(ctx.kip, ctx.post), "control: the boost outlives its row"

      deliver(@kip, undo_doc(@kip, ctx.announce))

      refute Boosts.boosted?(ctx.kip, ctx.post), "the boost stays after its Undo"
    end

    test "the post's origin is gone, and an Undo signed by another actor that names his Announce removes nothing",
         ctx do
      prune_ap_rows!([ctx.announce_id, ctx.post_id, ctx.post_id <> "/activity"])
      origin_gone!(ctx.post_id, 410)

      deliver(@karen, undo_doc(@karen, ctx.announce))

      assert Boosts.boosted?(ctx.kip, ctx.post), "another actor's Undo removed his boost"
    end

    test "an Undo signed by another actor that names his Announce removes nothing", ctx do
      prune_ap_rows!([ctx.announce_id, ctx.post_id, ctx.post_id <> "/activity"])

      deliver(@karen, undo_doc(@karen, ctx.announce))

      assert Boosts.boosted?(ctx.kip, ctx.post), "another actor's Undo removed his boost"
    end
  end
end
