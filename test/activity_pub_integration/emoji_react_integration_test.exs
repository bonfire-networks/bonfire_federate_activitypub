defmodule Bonfire.Federate.ActivityPub.EmojiReactIntegrationTest do
  # Baseline for re-enabling emoji reactions (https://github.com/bonfire-networks/bonfire-app/issues/1280,
  # https://github.com/bonfire-networks/bonfire-app/issues/1199): reactions go out as `EmojiReact`
  # (FEP-c0e0), and a remote custom emoji keeps its image
  use Bonfire.Federate.ActivityPub.DataCase

  # the `:todo` tests are the RED baseline for re-enabling emoji reactions, parked until then (team-docs/plans/emoji-reactions.md)

  import Bonfire.Files.Simulation
  import Tesla.Mock

  alias Bonfire.Posts
  alias Bonfire.Social.Likes
  alias Bonfire.Federate.ActivityPub.Outgoing

  @remote_actor "https://mocked.local/users/karen"
  @remote_emoji_url "https://misskey.local/files/webpublic-8f8a9768-7264-4171-88d6-2356aabeadcd"

  setup do
    mock(fn
      %{method: :get, url: @remote_actor} ->
        json(Simulate.actor_json(@remote_actor))

      %{method: :get, url: @remote_emoji_url} ->
        %Tesla.Env{
          status: 200,
          body: File.read!(icon_file().path),
          headers: [{"content-type", "image/png"}]
        }

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    :ok
  end

  defp published_post do
    {:ok, post} =
      Posts.publish(
        current_user: fake_user!(),
        post_attrs: %{post_content: %{html_body: "content"}},
        boundary: "public"
      )

    {:ok, ap_post} = Outgoing.push_now!(post)
    {post, ap_post}
  end

  describe "outgoing" do
    @tag :todo
    test "a unicode emoji reaction federates as an EmojiReact carrying the emoji" do
      {post, _} = published_post()

      {:ok, like} = Likes.like(fake_user!(), post, reaction_emoji: {"🎉", %{label: "tada"}})

      assert %ActivityPub.Object{data: data} = Outgoing.ap_activity!(like)
      assert data["type"] == "EmojiReact"
      assert data["content"] == "🎉"
    end

    @tag :todo
    test "a custom emoji reaction federates as an EmojiReact with its Emoji tag" do
      {post, _} = published_post()
      me = fake_user!()

      {:ok, context} =
        Bonfire.Files.EmojiUploader.add_emoji(me, icon_file(), "test custom emoji", ":test:")

      me = current_user(context)

      %{id: media_id} =
        Bonfire.Common.Settings.get([:custom_emoji, ":test:"], nil, me) |> Map.new()

      {:ok, like} = Likes.like(me, post, reaction_emoji: media_id)

      assert %ActivityPub.Object{data: data} = Outgoing.ap_activity!(like)
      assert data["type"] == "EmojiReact"
      assert data["content"] == ":test:"

      assert [%{"type" => "Emoji", "name" => ":test:", "icon" => %{"url" => url}}] = data["tag"]
      assert is_binary(url)
    end

    test "taking back an emoji reaction federates an Undo of the EmojiReact" do
      {post, _} = published_post()
      me = fake_user!()

      {:ok, like} = Likes.like(me, post, reaction_emoji: {"🎉", %{label: "tada"}})
      %ActivityPub.Object{data: %{"id" => react_ap_id}} = Outgoing.ap_activity!(like)

      assert {:ok, _} = Likes.unlike(me, post)

      assert ActivityPub.Object
             |> repo().all()
             |> Enum.any?(
               &(&1.data["type"] == "Undo" and
                   ActivityPub.Object.get_ap_id(&1.data["object"]) == react_ap_id)
             ),
             "taking back the reaction sent no Undo of the EmojiReact"
    end
  end

  describe "incoming" do
    @tag :todo
    test "a remote custom emoji reaction keeps the emoji's image" do
      {:ok, _} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      {_post, ap_post} = published_post()

      data =
        "../../../activity_pub/test/fixtures/custom-emoji-reaction.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("id", "#{@remote_actor}/likes/917ocsybgp")
        |> Map.put("actor", @remote_actor)
        |> Map.put("object", ap_post.data["object"])

      {:ok, data} = ActivityPub.Federator.Transformer.handle_incoming(data)

      assert {:ok, like} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)

      like =
        like
        |> repo().maybe_preload([edge: [:emoji]], skip_boundary_check: true)

      # the shape the like button and notifications render as an image (`media_type: "emoji"`)
      assert %Bonfire.Files.Media{media_type: "emoji"} = emoji = like.edge.emoji
      assert inspect(emoji) =~ "webpublic-8f8a9768"
    end

    @tag :todo
    test "a remote Undo of an EmojiReact removes the reaction" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      {post, ap_post} = published_post()

      data =
        "../fixtures/pleroma-emojireact.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("actor", @remote_actor)
        |> Map.put("object", ap_post.data["object"])

      {:ok, data} = ActivityPub.Federator.Transformer.handle_incoming(data)
      assert {:ok, _} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)

      {:ok, reactor} = Bonfire.Federate.ActivityPub.AdapterUtils.get_character(actor)
      assert Likes.liked?(reactor, post), "control: the reaction was received"

      undo = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "type" => "Undo",
        "id" => "#{@remote_actor}/undo/emojireact-1",
        "actor" => @remote_actor,
        "object" => data.data
      }

      {:ok, undo} = ActivityPub.Federator.Transformer.handle_incoming(undo)
      assert {:ok, _} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(undo)

      refute Likes.liked?(reactor, post)
    end
  end
end
