defmodule Bonfire.Federate.ActivityPub.GtsInteractionApprovalTest do
  @moduledoc """
  GoToSocial's `Accept` of an interaction its author approved without having been asked first (an "impolite" reply, like or boost), which it also sends to the author's followers: `object` is the interaction, `target` the post it's for, `result` the authorization. The interaction's author doesn't deliver it to us, so this `Accept` is how a follower's server learns of it, and it's expected to fetch and store it (GoToSocial's `docs/federation/interaction_controls.md`, "Broadcasting `Accept`s for the Benefit of Third Servers").
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  @moduletag :federation

  import Tesla.Mock

  alias ActivityPub.Federator.Workers.ReceiverWorker

  @public "https://www.w3.org/ns/activitystreams#Public"
  @author "https://gts.local/users/author"
  @interactor "https://replier.local/users/replier"
  @other "https://other.local/users/other"
  @post "https://gts.local/users/author/statuses/01POST"
  @unheld_post "https://gts.local/users/author/statuses/01UNHELD"
  @reply "https://replier.local/users/replier/statuses/01REPLY"
  @like "https://replier.local/users/replier/likes/01LIKE"

  defp note(id, author, extra \\ %{}) do
    Map.merge(
      %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => id,
        "type" => "Note",
        "attributedTo" => author,
        "content" => "some text",
        "to" => [@public],
        "published" => DateTime.utc_now() |> DateTime.to_iso8601()
      },
      extra
    )
  end

  setup do
    mock_global(fn
      %{method: :get, url: url} when url in [@author, @interactor, @other] ->
        json(Simulate.actor_json(url, url |> String.split("/") |> List.last()))

      %{method: :get, url: @reply} ->
        json(note(@reply, @interactor, %{"inReplyTo" => @post}))

      %{method: :get, url: @like} ->
        json(%{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => @like,
          "type" => "Like",
          "actor" => @interactor,
          "object" => @post
        })

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    # the author's post, which we hold as cafe does, by following them
    assert {:ok, _} =
             ReceiverWorker.perform(
               job(%{
                 "@context" => "https://www.w3.org/ns/activitystreams",
                 "id" => "#{@post}/activity",
                 "type" => "Create",
                 "actor" => @author,
                 "to" => [@public],
                 "object" => note(@post, @author)
               })
             )

    {:ok, %{pointer_id: post_id}} = ActivityPub.Object.get_cached(ap_id: @post)

    %{post_id: post_id}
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

  defp approval(actor, interaction, target) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{actor}/accepts/#{System.unique_integer([:positive])}",
      "type" => "Accept",
      "actor" => actor,
      "to" => [@interactor],
      "cc" => [@public, "#{actor}/followers"],
      "object" => interaction,
      "target" => target,
      "result" => "#{actor}/authorizations/#{System.unique_integer([:positive])}"
    }
  end

  defp held?(ap_id), do: match?({:ok, _}, ActivityPub.Object.get_cached(ap_id: ap_id))

  test "an approved reply we don't hold is fetched, and stored in the post's thread", %{
    post_id: post_id
  } do
    refute held?(@reply), "control: not held to begin with"

    assert {:ok, _} = ReceiverWorker.perform(job(approval(@author, @reply, @post)))

    assert {:ok, %{pointer_id: reply_id}} = ActivityPub.Object.get_cached(ap_id: @reply)
    assert is_binary(reply_id), "the reply became a post"

    reply =
      Bonfire.Common.Needles.get!(reply_id, skip_boundary_check: true)
      |> repo().maybe_preload(:replied)

    assert reply.replied.reply_to_id == post_id
  end

  # what GoToSocial's own posts carry when replies need approval: the approval is what lets the reply in
  test "an approved reply to a post whose policy asks for approval is stored too" do
    post = "#{@post}-policy"

    assert {:ok, _} =
             ReceiverWorker.perform(
               job(%{
                 "@context" => "https://www.w3.org/ns/activitystreams",
                 "id" => "#{post}/activity",
                 "type" => "Create",
                 "actor" => @author,
                 "to" => [@public],
                 "object" =>
                   note(post, @author, %{
                     "interactionPolicy" => %{
                       "canReply" => %{
                         "automaticApproval" => [@author],
                         "manualApproval" => [@public]
                       }
                     }
                   })
               })
             )

    {:ok, %{pointer_id: post_id}} = ActivityPub.Object.get_cached(ap_id: post)
    reply = "#{@reply}-policy"

    mock_global(fn
      %{method: :get, url: url} when url in [@author, @interactor, @other] ->
        json(Simulate.actor_json(url, url |> String.split("/") |> List.last()))

      %{method: :get, url: ^reply} ->
        json(note(reply, @interactor, %{"inReplyTo" => post}))

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    assert {:ok, _} = ReceiverWorker.perform(job(approval(@author, reply, post)))

    assert {:ok, %{pointer_id: reply_id}} = ActivityPub.Object.get_cached(ap_id: reply)
    assert is_binary(reply_id), "the reply became a post"

    assert (Bonfire.Common.Needles.get!(reply_id, skip_boundary_check: true)
            |> repo().maybe_preload(:replied)).replied.reply_to_id == post_id
  end

  test "an approved like is fetched, and counts", %{post_id: post_id} do
    assert {:ok, _} = ReceiverWorker.perform(job(approval(@author, @like, @post)))

    post = Bonfire.Common.Needles.get!(post_id, skip_boundary_check: true)
    assert Bonfire.Social.Likes.count(post) == 1
  end

  test "control: an approval by someone else than the post's author is cancelled, and nothing is fetched" do
    assert {:cancel, _} = ReceiverWorker.perform(job(approval(@other, @reply, @post)))
    refute held?(@reply)
  end

  test "control: an approval for a post we don't hold is cancelled, and nothing is fetched" do
    assert {:cancel, _} = ReceiverWorker.perform(job(approval(@author, @reply, @unheld_post)))
    refute held?(@reply)
  end
end
