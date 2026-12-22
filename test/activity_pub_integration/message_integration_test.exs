defmodule Bonfire.Federate.ActivityPub.MessageIntegrationTest do
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  alias Bonfire.Messages

  import Tesla.Mock

  @remote_instance "https://mocked.local"
  @remote_actor @remote_instance <> "/users/karen"

  setup do
    mock(&remote_mock/1)

    :ok
  end

  # what the remote instance answers; tests that add a media provider answer for it first and hand every other request here
  defp remote_mock(env) do
    case env do
      %{method: :get, url: @remote_actor} ->
        json(Simulate.actor_json(@remote_actor))

      %{
        method: :get,
        url: "https://mocked.local/.well-known/webfinger?resource=https%3A%2F%2Fmocked.local"
      } ->
        %Tesla.Env{status: 404, body: ""}

      %{
        method: :get,
        url: "https://mocked.local/.well-known/nodeinfo"
      } ->
        %Tesla.Env{status: 404, body: ""}

      # the author's followers collection, which a post addressed to it has us look up
      %{method: :get, url: "https://mocked.local/users/karen/followers"} ->
        %Tesla.Env{status: 404, body: ""}
    end
  end

  @fasp_base "https://fasp.example.com/fasp"

  # a registered media provider (`rms`) whose `features` list `content_types`, answered signed through the mock
  defp provider!(content_types) do
    Bonfire.Common.Cache.remove_group(:lists)
    key = Fasp.Keys.generate()

    {:ok, peer} =
      Bonfire.Fasp.Adapter.insert_peer(
        # built at runtime, so this file compiles without the FASP libraries (its tests that need them are tagged `:fasp`)
        struct(Fasp.Peer, %{
          role: :client,
          base_url: @fasp_base,
          local_id: Fasp.Keys.generate_id(),
          remote_id: "our-id-at-the-fasp",
          private_key: Fasp.Keys.generate(),
          remote_public_key: {:ed_pub, :ed25519, elem(key, 2)},
          capabilities: [%{"id" => "rms", "version" => "0.1"}],
          state: :registered
        })
      )

    Process.put(:ssrf_allow_hosts, ["fasp.example.com:443"])

    mock(fn
      %{method: :get, url: @fasp_base <> "/rms/v0/features"} ->
        body = Jason.encode!(%{"contentTypes" => content_types})
        # signed as a provider signs a response: over the status and the body's digest
        digest = HTTPSignatures.ContentDigest.build(body)
        {sig_input, sig} = Fasp.Signature.sign_response(key, peer.remote_id, 200, digest)

        %Tesla.Env{
          status: 200,
          body: body,
          headers: [
            {"content-type", "application/json"},
            {"content-digest", digest},
            {"signature-input", sig_input},
            {"signature", sig}
          ]
        }

      env ->
        remote_mock(env)
    end)

    peer
  end

  defp attached_image(name, type \\ "image/png") do
    %{
      "type" => "Document",
      "mediaType" => type,
      "url" => "https://mocked.local/media/#{name}"
    }
  end

  defp jobs(), do: Oban.Testing.all_enqueued(repo(), worker: Bonfire.Files.RemoteMediaWorker)
  defp store_jobs(), do: Enum.filter(jobs(), &is_binary(&1.args["ap_id"]))
  defp local_jobs(), do: Enum.filter(jobs(), &is_binary(&1.args["media_id"]))

  defp fasp_cache_public_images! do
    Bonfire.Common.Config.put([Bonfire.Files.RemoteMediaPresets, :values], %{
      public_image: :fasp_cache
    })
  end

  defp media!(name) do
    assert {:ok, media} = Bonfire.Files.Media.get_by_path("https://mocked.local/media/#{name}")
    media
  end

  defp public_note(actor, attachments) do
    remote_activity_json_with_mentions(actor, ActivityPub.Config.public_uri(), %{
      "attachment" => attachments
    })
  end

  describe "" do
    test "messages get queued to federate" do
      me = fake_user!()
      messaged = fake_user!()

      msg = "hey you have an epic text message"
      attrs = %{to_circles: [messaged.id], post_content: %{html_body: msg}}

      assert {:ok, message} = Messages.send(me, attrs)

      ap_activity = Bonfire.Federate.ActivityPub.Outgoing.ap_activity!(message)
      assert %{__struct__: ActivityPub.Object} = ap_activity

      Oban.Testing.assert_enqueued(repo(),
        worker: ActivityPub.Federator.Workers.PublisherWorker,
        args: %{"op" => "publish", "activity_id" => ap_activity.id, "repo" => repo()}
      )
    end

    test "can federate message" do
      me = fake_user!()
      messaged = fake_user!()
      msg = "hey you have an epic text message"
      attrs = %{to_circles: [messaged.id], post_content: %{html_body: msg}}
      assert {:ok, message} = Messages.send(me, attrs)

      {:ok, activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(message)

      assert activity.object.data["content"] =~ msg
    end

    test "can receive federated ChatMessage" do
      me = fake_user!()
      {:ok, local_actor} = ActivityPub.Actor.get_cached(pointer: me.id)
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      context = "blabla"

      object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "content" => "content",
        "type" => "ChatMessage"
      }

      to = [local_actor.ap_id]

      params = %{
        actor: actor,
        context: context,
        object: object,
        to: to
      }

      {:ok, activity} = ActivityPub.create(params)

      # the ONLY application here: these params leave `local` at its default (true), so `ActivityPub.create/1` stored it as ours and skipped the adapter
      assert {:ok, %Bonfire.Data.Social.Message{} = message} =
               Bonfire.Federate.ActivityPub.Incoming.receive_activity(activity)
    end

    test "creates a Message for an incoming private Note with @ mention" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      recipient = fake_user!()
      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      params =
        remote_activity_json_with_mentions(actor, recipient_actor)
        |> debug("json!")

      {:ok, activity} = ActivityPub.create(params)

      assert actor.data["id"] == activity.data["actor"]
      assert params.object["content"] == activity.object.data["content"]

      assert {:ok, %Bonfire.Data.Social.Message{} = message} =
               {:ok, activity.pointer}
               |> repo().maybe_preload(:post_content)

      assert message.post_content.html_body =~ params.object["content"]

      assert %{edges: feed} = Messages.list(recipient)
      assert List.first(feed).id == message.id

      refute =
        Bonfire.Social.FeedLoader.feed_contains?(:remote, message, current_user: recipient)
    end

    test "an incoming direct message queues a job to store each file attached, and a public note queues none" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      recipient = fake_user!()
      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      image = fn name ->
        %{
          "type" => "Document",
          "mediaType" => "image/png",
          "url" => "https://mocked.local/media/#{name}.png"
        }
      end

      queued = fn ->
        Oban.Testing.all_enqueued(repo(), worker: Bonfire.Files.RemoteMediaWorker)
        |> Enum.map(& &1.args["media_id"])
        |> Enum.sort()
      end

      params =
        remote_activity_json_with_mentions(actor, recipient_actor, %{
          "attachment" => [
            image.("a"),
            image.("b"),
            # a link with text of its own is a link card, not a file
            %{"type" => "Link", "href" => "https://mocked.local/page", "name" => "A page"}
          ]
        })

      assert {:ok, activity} = ActivityPub.create(params)
      assert %Bonfire.Data.Social.Message{} = activity.pointer

      assert {:ok, a} = Bonfire.Files.Media.get_by_path("https://mocked.local/media/a.png")
      assert {:ok, b} = Bonfire.Files.Media.get_by_path("https://mocked.local/media/b.png")
      assert is_nil(a.file) and is_nil(b.file)
      assert queued.() == Enum.sort([a.id, b.id])

      # each job names the message's local recipient, so it shows on that user's own status page
      assert [recipient.id] ==
               Oban.Testing.all_enqueued(repo(), worker: Bonfire.Files.RemoteMediaWorker)
               |> Enum.map(& &1.args["user_id"])
               |> Enum.uniq()

      public =
        remote_activity_json_with_mentions(actor, ActivityPub.Config.public_uri(), %{
          "attachment" => [image.("c")]
        })

      assert {:ok, public_activity} = ActivityPub.create(public)
      assert %Bonfire.Data.Social.Post{} = public_activity.pointer
      assert {:ok, c} = Bonfire.Files.Media.get_by_path("https://mocked.local/media/c.png")
      refute c.id in queued.()
      assert length(queued.()) == 2

      # a post to the author's followers (that also names the recipient) is not a message but is not public: its private media is kept here too
      followers = actor.data["followers"]
      assert is_binary(followers)

      followers_only =
        remote_activity_json_with_mentions(actor, recipient_actor, %{
          "attachment" => [image.("d")],
          "to" => [followers],
          "cc" => [recipient_actor.ap_id]
        })
        |> Map.merge(%{to: [followers], cc: [recipient_actor.ap_id]})

      assert {:ok, followers_activity} = ActivityPub.create(followers_only)
      assert %Bonfire.Data.Social.Post{} = followers_activity.pointer
      assert {:ok, d} = Bonfire.Files.Media.get_by_path("https://mocked.local/media/d.png")
      assert d.id in queued.()
      assert length(queued.()) == 3

      # with every kind loaded from where it was posted, a message queues nothing
      Bonfire.Common.Config.put([Bonfire.Files.RemoteMediaPresets, :preset], :origin)

      on_exit(fn ->
        Bonfire.Common.Config.put([Bonfire.Files.RemoteMediaPresets, :preset], :default)
      end)

      assert {:ok, _} =
               ActivityPub.create(
                 remote_activity_json_with_mentions(actor, recipient_actor, %{
                   "attachment" => [image.("e")]
                 })
               )

      assert {:ok, e} = Bonfire.Files.Media.get_by_path("https://mocked.local/media/e.png")
      refute e.id in queued.()
      assert length(queued.()) == 3
    end

    # Not a `Message`: a message names its recipients, so the moderators would see each other and a reply would show them. It is a private post that mentions the bot, which the moderators are given read access to without being tagged.
    test "a private Note to the instance's federation bot is a post readable by whoever can moderate the instance, who are notified, and by nobody else" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      {:ok, bot} = Bonfire.Federate.ActivityPub.Adapter.get_or_create_service_actor()
      moderator = Bonfire.Me.Fake.instance_moderator!(fake_user!())
      {:ok, admin} = Bonfire.Me.Users.make_admin(fake_user!(), skip_boundary_check: true)
      someone_else = fake_user!()

      params = remote_activity_json_with_mentions(actor, bot)
      {:ok, activity} = ActivityPub.create(params)

      assert %Bonfire.Data.Social.Post{id: post_id} = post = activity.pointer

      for staff <- [moderator, admin] do
        assert {:ok, _} = Bonfire.Posts.read(post_id, current_user: staff)

        assert Bonfire.Social.FeedLoader.feed_contains?(:notifications, post, current_user: staff)
      end

      assert {:error, _} = Bonfire.Posts.read(post_id, current_user: someone_else)
    end

    test "a public Note that mentions the instance's federation bot is in the notifications of whoever can moderate the instance, and in nobody else's" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      {:ok, bot} = Bonfire.Federate.ActivityPub.Adapter.get_or_create_service_actor()
      moderator = Bonfire.Me.Fake.instance_moderator!(fake_user!())
      {:ok, admin} = Bonfire.Me.Users.make_admin(fake_user!(), skip_boundary_check: true)
      someone_else = fake_user!()

      params = remote_activity_json_with_mentions(actor, [bot, ActivityPub.Config.public_uri()])
      {:ok, activity} = ActivityPub.create(params)
      post = activity.pointer

      assert Bonfire.Social.FeedLoader.feed_contains?(:notifications, post,
               current_user: moderator
             )

      assert Bonfire.Social.FeedLoader.feed_contains?(:notifications, post, current_user: admin)

      refute Bonfire.Social.FeedLoader.feed_contains?(:notifications, post,
               current_user: someone_else
             )
    end

    # A message to the bot is turned into a private post that mentions it, as an incoming one is, so that the moderators it is for are not named on it as recipients.
    test "a message a local user sends to the instance's federation bot is a private post readable by whoever can moderate the instance, who are notified, and by nobody else" do
      me = fake_user!()
      someone = fake_user!()
      bot = Bonfire.Federate.ActivityPub.AdapterUtils.get_or_create_service_character()
      moderator = Bonfire.Me.Fake.instance_moderator!(fake_user!())
      {:ok, admin} = Bonfire.Me.Users.make_admin(fake_user!(), skip_boundary_check: true)

      # prove the positive first: a message to an ordinary user is still a message
      assert {:ok, %Bonfire.Data.Social.Message{}} =
               Messages.send(me, %{to_circles: [someone.id], post_content: %{html_body: "hi"}})

      assert {:ok, %Bonfire.Data.Social.Post{id: post_id} = post} =
               Messages.send(me, %{to_circles: [bot.id], post_content: %{html_body: "hello bot"}})

      for staff <- [moderator, admin] do
        assert {:ok, _} = Bonfire.Posts.read(post_id, current_user: staff)

        assert Bonfire.Social.FeedLoader.feed_contains?(:notifications, post, current_user: staff)
      end

      assert {:error, _} = Bonfire.Posts.read(post_id, current_user: fake_user!())

      tagged =
        repo().all(
          Ecto.Query.from(t in Bonfire.Tag.Tagged, where: t.id == ^post_id, select: t.tag_id)
        )

      assert bot.id in tagged
      refute moderator.id in tagged
      refute admin.id in tagged
    end

    test "rejects a Message for an incoming private Note for a user with federation disabled" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)

      recipient = fake_user!()

      recipient =
        Bonfire.Federate.ActivityPub.disable(recipient)
        ~> current_user()

      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      params =
        remote_activity_json_with_mentions(actor, recipient_actor)
        |> info("json!")

      assert {:cancel, {:rejected, _}} = ActivityPub.create(params)
    end
  end

  describe "the attachments of a public post, with a media provider" do
    alias Bonfire.Files.{Hold, RemoteMedia}

    setup do
      # no provider cached from another test; Config is global, so every knob is put back
      Bonfire.Common.Cache.remove_group(:lists)

      reset = fn ->
        Bonfire.Common.Config.put([Bonfire.Files.RemoteMediaPresets, :values], %{})
        Bonfire.Common.Cache.remove_group(:lists)
      end

      reset.()
      on_exit(reset)
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      {:ok, actor: actor}
    end

    @tag :fasp
    test "a provider that lists the type gets one store job for the post, with the AP id and every row it takes, and no local job",
         %{
           actor: actor
         } do
      peer = provider!(["image/png"])
      fasp_cache_public_images!()

      params = public_note(actor, [attached_image("a.png"), attached_image("b.png")])
      assert {:ok, _activity} = ActivityPub.create(params)

      a = media!("a.png")
      b = media!("b.png")
      assert is_nil(a.file) and is_nil(b.file)

      assert [job] = store_jobs()
      assert job.args["ap_id"] == params.object["id"]
      assert job.args["peer_id"] == peer.local_id
      assert Enum.sort(job.args["media_ids"]) == Enum.sort([a.id, b.id])
      assert local_jobs() == []

      # the row is not stored here, so it is shown as a link to its origin
      assert RemoteMedia.pending?(RemoteMedia.mark_pending(a, :public))
    end

    @tag :fasp
    test "a row whose knob says :local_cache is stored here: a local job and no store job", %{
      actor: actor
    } do
      provider!(["image/png"])

      Bonfire.Common.Config.put([Bonfire.Files.RemoteMediaPresets, :values], %{
        public_image: :local_cache
      })

      assert {:ok, _} = ActivityPub.create(public_note(actor, [attached_image("a.png")]))

      a = media!("a.png")
      assert store_jobs() == []
      assert [%{args: %{"media_id" => id}}] = local_jobs()
      assert id == a.id
      assert RemoteMedia.pending?(RemoteMedia.mark_pending(a, :public))
    end

    @tag :fasp
    test "a post to followers only is not sent to the provider: a local job and no store job", %{
      actor: actor
    } do
      provider!(["image/png"])
      fasp_cache_public_images!()
      recipient = fake_user!()
      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)
      followers = actor.data["followers"]

      params =
        remote_activity_json_with_mentions(actor, recipient_actor, %{
          "attachment" => [attached_image("d.png")],
          "to" => [followers],
          "cc" => [recipient_actor.ap_id]
        })
        |> Map.merge(%{to: [followers], cc: [recipient_actor.ap_id]})

      assert {:ok, _} = ActivityPub.create(params)

      d = media!("d.png")
      assert store_jobs() == []
      assert [%{args: %{"media_id" => id}}] = local_jobs()
      assert id == d.id
    end

    test "no provider: the fallback knob decides, :local_cache (default) queues the local job and :origin none",
         %{
           actor: actor
         } do
      fasp_cache_public_images!()

      assert {:ok, _} = ActivityPub.create(public_note(actor, [attached_image("a.png")]))
      a = media!("a.png")
      assert store_jobs() == []
      assert [%{args: %{"media_id" => id}}] = local_jobs()
      assert id == a.id

      Bonfire.Common.Config.put([Bonfire.Files.RemoteMediaPresets, :values], %{
        public_image: :fasp_cache,
        fallback_image: :origin
      })

      assert {:ok, _} = ActivityPub.create(public_note(actor, [attached_image("b.png")]))
      b = media!("b.png")
      assert store_jobs() == []
      assert [%{args: %{"media_id" => ^id}}] = local_jobs()
      refute RemoteMedia.pending?(RemoteMedia.mark_pending(b, :public))
    end

    @tag :fasp
    test "a provider that lists only another type is as no provider: the fallback knob decides",
         %{
           actor: actor
         } do
      provider!(["image/webp"])
      fasp_cache_public_images!()

      assert {:ok, _} = ActivityPub.create(public_note(actor, [attached_image("a.png")]))

      a = media!("a.png")
      assert store_jobs() == []
      assert [%{args: %{"media_id" => id}}] = local_jobs()
      assert id == a.id
    end

    @tag :fasp
    test "a row that already has a hold with the provider is not sent again", %{actor: actor} do
      peer = provider!(["image/png"])
      fasp_cache_public_images!()

      assert {:ok, _} = ActivityPub.create(public_note(actor, [attached_image("a.png")]))
      a = media!("a.png")
      assert [_] = store_jobs()

      assert {:ok, _} =
               repo().insert(
                 Hold.changeset(%{
                   id: a.id,
                   peer_id: peer.local_id,
                   request_id: "r1",
                   status: :enqueued
                 })
               )

      # the same URL again (another post): the same row, which the provider already has
      assert {:ok, _} = ActivityPub.create(public_note(actor, [attached_image("a.png")]))
      assert media!("a.png").id == a.id
      assert [_] = store_jobs()
      assert local_jobs() == []
    end
  end
end
