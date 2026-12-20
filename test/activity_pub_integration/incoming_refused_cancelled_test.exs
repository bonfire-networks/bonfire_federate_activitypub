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
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    mock(fn
      %{method: :get, url: @remote_actor} -> json(Simulate.actor_json(@remote_actor))
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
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

  defp post!(author, boundary) do
    {:ok, post} =
      Posts.publish(
        current_user: author,
        post_attrs: %{post_content: %{html_body: "content"}},
        boundary: boundary
      )

    post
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

      assert {:cancel, reason} = ReceiverWorker.perform(job(like(post, n)))
      assert reason =~ "Not found"
      assert Bonfire.Social.Likes.count(post) in [0, nil]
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

      assert {:cancel, reason} = ReceiverWorker.perform(job(reply(post, n)))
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
