defmodule Bonfire.Federate.ActivityPub.IncomingRefusedCancelledTest do
  @moduledoc """
  An incoming activity that Bonfire refuses for a reason that will not change on a retry (the object's boundary doesn't allow it, what it points at doesn't exist) ends its job as cancelled, with the reason, not as an error that is retried and reported.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  @moduletag :federation

  import Tesla.Mock

  alias Bonfire.Posts
  alias ActivityPub.Federator.Workers.ReceiverWorker

  @remote_actor "https://mocked.local/users/karen"
  @other_actor "https://mocked.local/users/kip"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    # the actor advertises its `featured` collection when first fetched: an incoming `Add` is routed to pins by the cached actor's property that points at its `target`, so an actor cached without it would not be
    mock(fn
      %{method: :get, url: url} when url in [@remote_actor, @other_actor] ->
        json(Map.put(Simulate.actor_json(url), "featured", "#{url}/featured"))

      %{method: :get, url: url}
      when url in ["#{@remote_actor}/featured", "#{@other_actor}/featured"] ->
        json(%{"type" => "OrderedCollection", "id" => url, "orderedItems" => []})

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    {:ok, _actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)

    %{author: fake_user!(), n: System.unique_integer([:positive])}
  end

  defp job(received) do
    %Oban.Job{
      attempt: 1,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => received,
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => received["actor"]
      }
    }
  end

  defp post!(author, boundary, opts \\ []) do
    {:ok, post} =
      Posts.publish(
        [
          current_user: author,
          post_attrs: %{post_content: %{html_body: "content"}},
          boundary: boundary
        ] ++ opts
      )

    post
  end

  # a public post that its author took one role away from for the remote actor: they still see it, but the role refuses the reaction
  defp post_refusing!(author, role) do
    {:ok, remote} =
      Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_character_by_ap_id(@remote_actor)

    post!(author, "public", to_circles: %{remote.id => role})
  end

  defp like(post, n) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{@remote_actor}/likes/#{n}",
      "type" => "Like",
      "actor" => @remote_actor,
      "object" => Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true),
      "to" => [@public]
    }
  end

  describe "a Like" do
    test "control: of a post its boundary lets them like, is applied", %{author: author, n: n} do
      post = post!(author, "public")

      assert {:ok, _} = ReceiverWorker.perform(job(like(post, n)))
      assert Bonfire.Social.Likes.count(post) == 1
    end

    test "of a local-only post, which they can't see, is cancelled as not found", %{
      author: author,
      n: n
    } do
      post = post!(author, "local")

      assert {:cancel, {:not_found, reason}} = ReceiverWorker.perform(job(like(post, n)))
      assert reason =~ "Like"
      assert Bonfire.Social.Likes.count(post) in [0, nil]
    end
  end

  describe "a Like their role refuses" do
    test "of a post whose boundary doesn't let them like it, is cancelled with the reason", %{
      author: author,
      n: n
    } do
      post = post_refusing!(author, "cannot_react_or_more")

      assert {:cancel, {_code, reason}} = ReceiverWorker.perform(job(like(post, n)))
      assert reason =~ "permission"
      assert Bonfire.Social.Likes.count(post) in [0, nil]
    end
  end

  defp announce(post, n) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{@remote_actor}/announces/#{n}",
      "type" => "Announce",
      "actor" => @remote_actor,
      "object" => Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true),
      "to" => [@public]
    }
  end

  describe "an Announce" do
    test "control: of a post its boundary lets them boost, is applied", %{author: author, n: n} do
      post = post!(author, "public")

      assert {:ok, _} = ReceiverWorker.perform(job(announce(post, n)))
      assert Bonfire.Social.Boosts.count(post) == 1
    end

    test "of a post whose boundary doesn't let them boost it, is cancelled with the reason", %{
      author: author,
      n: n
    } do
      post = post_refusing!(author, "cannot_share_or_more")

      assert {:cancel, {_code, reason}} = ReceiverWorker.perform(job(announce(post, n)))
      assert reason =~ "permission"
      assert Bonfire.Social.Boosts.count(post) in [0, nil]
    end
  end

  defp feature(post, n) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{@remote_actor}/adds/#{n}",
      "type" => "Add",
      "actor" => @remote_actor,
      "object" => Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true),
      "target" => "#{@remote_actor}/featured",
      "to" => [@public]
    }
  end

  describe "an Add to their featured collection" do
    test "control: of a post their boundary lets them pin, is applied", %{author: author, n: n} do
      post = post!(author, "public")

      assert {:ok, _} = ReceiverWorker.perform(job(feature(post, n)))
    end

    test "of a post whose boundary doesn't let them pin it, is cancelled with the reason", %{
      author: author,
      n: n
    } do
      post = post_refusing!(author, "cannot_share_or_more")

      assert {:cancel, {_code, reason}} = ReceiverWorker.perform(job(feature(post, n)))
      assert reason =~ "permission"
    end

    test "into someone else's featured collection, is cancelled with the reason", %{
      author: author,
      n: n
    } do
      post = post!(author, "public")

      {:ok, other} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @other_actor)

      # the collection's owner is named in `cc`, which is how an `Add` into someone else's collection is routed to the pins
      into_others =
        feature(post, n)
        |> Map.merge(%{"target" => "#{@other_actor}/featured", "cc" => [@other_actor]})

      assert {:cancel, {_code, reason}} = ReceiverWorker.perform(job(into_others))
      assert reason =~ "permission"
      refute Bonfire.Social.Pins.pinned?(other.pointer_id, post)
    end
  end

  describe "an Add into a collection no actor advertises" do
    @unadvertised_actor "https://mocked.local/users/jo"

    setup do
      mock(fn
        %{method: :get, url: @unadvertised_actor} ->
          json(Simulate.actor_json(@unadvertised_actor))

        %{method: :get, url: url} ->
          if url == "#{@unadvertised_actor}/featured",
            do: json(%{"type" => "OrderedCollection", "id" => url, "orderedItems" => []}),
            else: %Tesla.Env{status: 404, body: ""}
      end)

      {:ok, _actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @unadvertised_actor)
      :ok
    end

    test "is cancelled with its target in the reason, rather than handled as a new post", %{
      author: author,
      n: n
    } do
      post = post!(author, "public")

      add =
        feature(post, n)
        |> Map.merge(%{
          "actor" => @unadvertised_actor,
          "id" => "#{@unadvertised_actor}/adds/#{n}",
          "target" => "#{@unadvertised_actor}/featured"
        })

      assert {:cancel, {_code, reason}} = ReceiverWorker.perform(job(add))
      assert reason =~ "#{@unadvertised_actor}/featured"
      assert {:ok, _} = Bonfire.Posts.read(post.id, current_user: author)
    end
  end

  defp note(to, n) do
    id = "#{@remote_actor}/notes/#{n}"

    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{id}/activity",
      "type" => "Create",
      "actor" => @remote_actor,
      "to" => [to],
      "object" => %{
        "id" => id,
        "type" => "Note",
        "attributedTo" => @remote_actor,
        "content" => "a direct message",
        "to" => [to],
        "published" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
    }
  end

  defp reply(post, n) do
    %{"object" => object} = create = note(@public, n)

    %{
      create
      | "object" =>
          Map.put(
            object,
            "inReplyTo",
            Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true)
          )
    }
  end

  describe "a reply" do
    test "control: to a post open to replies, is applied", %{author: author, n: n} do
      post = post!(author, "public")

      assert {:ok, _} = ReceiverWorker.perform(job(reply(post, n)))
    end

    test "to a post its author closed to replies, is cancelled", %{author: author, n: n} do
      post = post!(author, "public")
      assert {:ok, _} = Bonfire.Boundaries.Blocks.lock(post, current_user: author)

      assert {:cancel, {_code, reason}} = ReceiverWorker.perform(job(reply(post, n)))
      assert reason =~ "permission"
    end
  end

  describe "an Announce of a reply we fetch to count it" do
    test "to a post its author closed to replies, is cancelled", %{author: author, n: n} do
      post = post!(author, "public")
      assert {:ok, _} = Bonfire.Boundaries.Blocks.lock(post, current_user: author)

      %{"object" => note} = reply(post, n)
      note_id = note["id"]

      mock(fn
        %{method: :get, url: url} when url in [@remote_actor, @other_actor] ->
          json(Simulate.actor_json(url))

        %{method: :get, url: ^note_id} ->
          json(Map.put(note, "@context", "https://www.w3.org/ns/activitystreams"))

        %{method: :get} ->
          %Tesla.Env{status: 404, body: ""}
      end)

      announce = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "#{@other_actor}/announces/#{n}",
        "type" => "Announce",
        "actor" => @other_actor,
        "object" => note["id"],
        "to" => [@public]
      }

      assert {:cancel, {_code, reason}} = ReceiverWorker.perform(job(announce))
      assert reason =~ "permission"
    end
  end

  describe "a direct message" do
    test "control: to a user we have, is delivered", %{author: recipient, n: n} do
      assert {:ok, _} =
               ReceiverWorker.perform(
                 job(note(Bonfire.Me.Characters.character_url(recipient), n))
               )
    end
  end

  defp undo_follow(followed_ap_id, n) do
    follow_id = "#{@remote_actor}/follows/#{n}"

    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{follow_id}/undo",
      "type" => "Undo",
      "actor" => @remote_actor,
      "to" => [followed_ap_id],
      "object" => %{
        "id" => follow_id,
        "type" => "Follow",
        "actor" => @remote_actor,
        "object" => followed_ap_id
      }
    }
  end

  describe "an Undo of a Follow" do
    test "control: of a follow we have, unfollows", %{author: followed, n: n} do
      followed_ap_id = Bonfire.Me.Characters.character_url(followed)

      follow = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "#{@remote_actor}/follows/#{n}",
        "type" => "Follow",
        "actor" => @remote_actor,
        "to" => [followed_ap_id],
        "object" => followed_ap_id
      }

      assert {:ok, _} = ReceiverWorker.perform(job(follow))
      assert {:ok, _} = ReceiverWorker.perform(job(undo_follow(followed_ap_id, n)))
    end

    test "of a follow we never had, is cancelled", %{author: followed, n: n} do
      assert {:cancel, _} =
               ReceiverWorker.perform(
                 job(undo_follow(Bonfire.Me.Characters.character_url(followed), n))
               )
    end
  end
end
