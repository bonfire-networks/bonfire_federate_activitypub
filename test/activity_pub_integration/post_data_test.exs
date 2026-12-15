defmodule Bonfire.Federate.ActivityPub.PostDataTest do
  use Bonfire.Federate.ActivityPub.DataCase
  import Tesla.Mock
  alias Bonfire.Posts
  alias Bonfire.Common.Text
  use Mneme
  @remote_instance "https://mocked.local"
  @remote_actor @remote_instance <> "/users/karen"

  setup do
    Process.put(:federating, true)

    mock(fn
      %{method: :get, url: @remote_actor} ->
        json(Simulate.actor_json(@remote_actor))

      %{
        method: :get,
        url: "https://mocked.local/.well-known/webfinger?resource=https%3A%2F%2Fmocked.local"
      } ->
        %Tesla.Env{status: 404, body: ""}

      %{method: :get, url: "https://developer.mozilla.org/en-US/docs/Web/API/"} ->
        %Tesla.Env{status: 200, body: "<title>Web API</title>"}

      %{
        method: :get,
        url:
          "https://developer.mozilla.org/.well-known/webfinger?resource=https%3A%2F%2Fdeveloper.mozilla.org"
      } ->
        %Tesla.Env{status: 404, body: ""}

      %{method: :get, url: "https://developer.mozilla.org/.well-known/nodeinfo"} ->
        %Tesla.Env{status: 404, body: ""}

      %{
        method: :get,
        url: "https://mocked.local/.well-known/nodeinfo"
      } ->
        %Tesla.Env{status: 404, body: ""}
    end)

    :ok
  end

  describe "" do
    test "local posts get queued to federate" do
      attrs = %{
        post_content: %{
          summary: "summary",
          html_body: "<p>epic html message</p>"
        }
      }

      user = fake_user!()

      assert {:ok, post} =
               Posts.publish(
                 current_user: user,
                 post_attrs: attrs,
                 boundary: "public"
               )

      ap_activity = Bonfire.Federate.ActivityPub.Outgoing.ap_activity!(post)
      assert %{__struct__: ActivityPub.Object} = ap_activity

      Oban.Testing.assert_enqueued(repo(),
        worker: ActivityPub.Federator.Workers.PublisherWorker,
        args: %{"op" => "publish", "activity_id" => ap_activity.id, "repo" => repo()}
      )
    end

    test "creates a Note for short posts" do
      user = fake_user!()
      attrs = %{post_content: %{html_body: "content"}}

      {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "public")

      assert {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)

      # debug(ap_activity)
      assert ap_activity.object.data["content"] =~ post.post_content.html_body
      assert ap_activity.object.data["type"] == "Note"
    end

    test "creates a Note for short posts with an external link" do
      user = fake_user!()
      content = "content"
      link = "https://developer.mozilla.org/en-US/docs/Web/API/"
      attrs = %{post_content: %{html_body: "#{content} #{link}"}}

      {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "public")

      assert {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)

      # debug(ap_activity)
      assert ap_activity.object.data["content"] =~ content
      assert ap_activity.object.data["content"] =~ link
      assert ap_activity.object.data["type"] == "Note"
      # TODO: when we attach link metadata
      # assert is_list(ap_activity.object.data["tag"]) and ap_activity.object.data["tag"] != []
    end

    test "creates a Note for short posts with an internal link" do
      user = fake_user!()
      content = "content"
      link = "https://developer.mozilla.org/en-US/docs/Web/API/"
      attrs = %{post_content: %{html_body: "#{content} [a link](#{link})"}}

      {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "public")

      assert {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)

      # debug(ap_activity)
      assert ap_activity.object.data["content"] =~ content
      assert ap_activity.object.data["content"] =~ link
      assert ap_activity.object.data["type"] == "Note"
      # TODO: when we attach link metadata
      # assert is_list(ap_activity.object.data["tag"]) and ap_activity.object.data["tag"] != []
    end

    # NOTE: we now create Article only for Article type
    @tag :skip
    test "creates an Article for long posts with a title" do
      user = fake_user!()

      attrs = %{
        post_content: %{name: "title", html_body: String.duplicate("very long content ", 100)}
      }

      {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "public")

      assert {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)

      # debug(ap_activity)
      assert (ap_activity.object.data["content"] || ap_activity.object.data["summary"]) =~
               post.post_content.html_body

      assert ap_activity.object.data["type"] == "Article"
      assert ap_activity.object.data["preview"]["type"] == "Note"
    end

    test "Outgoing federated can be disabled by each user" do
      user = fake_user!()

      user =
        Bonfire.Federate.ActivityPub.disable(user)
        ~> current_user()

      attrs = %{post_content: %{html_body: "content"}}

      {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "public")

      assert_raise(RuntimeError, fn ->
        Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)
        |> debug
      end)
    end

    test "does not publish private Posts with no recipients" do
      user = fake_user!()

      attrs = %{post_content: %{html_body: "content"}}

      {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "mentions")

      assert_raise(RuntimeError, fn ->
        Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)
        |> debug
      end)
    end

    test "dropping a local activity with no recipients is logged loudly enough to see in prod" do
      # Exercised directly rather than through `push_now!`, because the real drop happens inside an async federation task whose logs `capture_log` in this process never sees.
      activity = %{
        "type" => "Create",
        "actor" => "https://mocked.local/users/karen",
        "to" => [],
        "cc" => [],
        "object" => %{"type" => "Note", "content" => "nobody to send to", "to" => [], "cc" => []}
      }

      log =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          # this silently discards a user's post, so it must not be invisible at prod log level
          assert :ignore = ActivityPub.MRF.filter(activity, is_local: true)
        end)

      assert log =~ "no recipients",
             "expected the silent drop to be logged at warning level or above, got: #{inspect(log)}"
    end

    test "does not publish private Posts publicly" do
      user = fake_user!()
      to = fake_user!()

      content = "a note to"
      mention = to.character.username
      attrs = %{post_content: %{html_body: "#{content} @#{mention}"}}

      {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "mentions")

      assert {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)

      # debug(ap_activity)
      assert ap_activity.object.data["content"] =~ content
      assert ap_activity.object.data["content"] =~ mention

      assert ActivityPub.Config.public_uri() not in ap_activity.data["to"]
    end

    test "Reply publishing works (if also @ mentioning the OP)" do
      attrs = %{
        post_content: %{
          summary: "summary",
          html_body: "<p>epic html message</p>"
        }
      }

      user = fake_user!()
      ap_user = ActivityPub.Actor.get_cached!(pointer: user.id)
      replier = fake_user!()

      assert {:ok, post} =
               Posts.publish(
                 current_user: user,
                 post_attrs: attrs,
                 boundary: "public"
               )

      assert {:ok, original_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)

      attrs_reply = %{
        post_content: %{
          summary: "summary",
          name: "name 2",
          html_body: "@#{user.character.username} epic response"
        },
        reply_to_id: post.id
      }

      assert {:ok, post_reply} =
               Posts.publish(
                 current_user: replier,
                 post_attrs: attrs_reply,
                 boundary: "public"
               )

      assert {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post_reply)

      assert ap_activity.object.data["inReplyTo"] ==
               original_activity.object.data["id"]

      assert ap_user.ap_id in ap_activity.data["to"] or ap_user.ap_id in ap_activity.data["cc"]
    end

    test "mention publishing works" do
      me = fake_user!()
      mentioned = fake_user!()
      ap_user = ActivityPub.Actor.get_cached!(pointer: mentioned.id)
      msg = "hey @#{mentioned.character.username} you have an epic text message"
      attrs = %{post_content: %{html_body: msg}}

      assert {:ok, post} =
               Posts.publish(
                 current_user: me,
                 post_attrs: attrs,
                 boundary: "mentions"
               )

      assert {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)

      assert ap_user.ap_id in ap_activity.data["to"] or ap_user.ap_id in ap_activity.data["cc"]
    end

    test "creates a Post for an incoming public Note" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)

      to = [
        ActivityPub.Config.public_uri()
      ]

      params = remote_activity_json(actor, to)

      {:ok, activity} = ActivityPub.create(params)

      assert actor.data["id"] == activity.data["actor"]
      assert params.object["content"] == activity.object.data["content"]

      assert {:ok, post} =
               {:ok, activity.pointer}
               |> repo().maybe_preload(:post_content)

      assert post.post_content.html_body =~ params.object["content"]

      assert Bonfire.Social.FeedLoader.feed_contains?(:remote, post)

      # debug(feed_entry)
    end

    # an interaction policy (Mastodon gives every non-public post `canQuote` for its author only) grants or denies verbs, it names nobody the post is sent to, so it doesn't make the post a message
    test "creates a private Post, not a message, for an incoming non-public Note that addresses nobody we know but has an interaction policy" do
      # the recipient is someone their server no longer has
      mock(fn
        %{method: :get, url: @remote_actor} -> json(Simulate.actor_json(@remote_actor))
        %{method: :get} -> %Tesla.Env{status: 404, body: ""}
      end)

      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)

      to = [@remote_instance <> "/users/someone-we-dont-know"]

      params =
        remote_activity_json(actor, to, %{
          "to" => to,
          "interactionPolicy" => %{"canQuote" => %{"automaticApproval" => [@remote_actor]}}
        })

      assert {:ok, activity} = ActivityPub.create(params)
      assert %Bonfire.Data.Social.Post{} = post = activity.pointer

      refute Bonfire.Social.FeedLoader.feed_contains?(:remote, post)
    end

    test "creates a Post for an incoming public Note with link and fetches link metadata" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)

      to = [
        ActivityPub.Config.public_uri()
      ]

      # Create a Note with a link but no attachment/preview
      content = "Check out this great link: "
      link_url = "https://developer.mozilla.org/en-US/docs/Web/API/"
      content_with_link = "#{content} <a href=\"#{link_url}\">a link</a>"

      object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "content" => content_with_link,
        "type" => "Note",
        "published" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "attributedTo" => actor.ap_id,
        "to" => to
      }

      params = %{
        actor: actor,
        object: object,
        to: to,
        context: nil
      }

      {:ok, activity} = ActivityPub.create(params)

      assert actor.data["id"] == activity.data["actor"]
      assert activity.object.data["content"] =~ link_url

      # the ONLY application here: these params leave `local` at its default (true), so `ActivityPub.create/1` stored it as ours and skipped the adapter
      assert {:ok, post} =
               Bonfire.Federate.ActivityPub.Incoming.receive_activity(activity)
               |> repo().maybe_preload([:post_content, :media])

      assert post.post_content.html_body =~ content
      assert post.post_content.html_body =~ link_url

      # Verify that link preview metadata was fetched locally
      assert length(post.media || []) > 0

      link_preview =
        List.first(post.media)
        |> debug("link_preview")

      assert String.trim_trailing(link_preview.path, "/") == String.trim_trailing(link_url, "/")
      assert e(link_preview.metadata, "other", "title", nil) =~ "Web API"

      assert Bonfire.Social.FeedLoader.feed_contains?(:remote, post)
    end

    test "creates a Post and notifies mentioned users for an incoming public Note" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      recipient = fake_user!()
      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      to = [
        recipient_actor,
        ActivityPub.Config.public_uri()
      ]

      params = remote_activity_json_with_mentions(actor, to)
      {:ok, activity} = ActivityPub.create(params)

      assert actor.data["id"] == activity.data["actor"]
      assert params.object["content"] == activity.object.data["content"]

      assert {:ok, post} =
               {:ok, activity.pointer}
               |> repo().maybe_preload(:post_content)

      assert post.post_content.html_body =~ params.object["content"]

      assert Bonfire.Social.FeedLoader.feed_contains?(:remote, post)

      assert Bonfire.Social.FeedLoader.feed_contains?(:notifications, post,
               current_user: recipient
             )
    end

    test "creates a Post but does not notify mentioned user who has federation disabled" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)

      recipient = fake_user!()

      recipient =
        Bonfire.Federate.ActivityPub.disable(recipient)
        ~> current_user()

      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      to = [
        recipient_actor,
        ActivityPub.Config.public_uri()
      ]

      params = remote_activity_json_with_mentions(actor, to)

      {:ok, activity} = ActivityPub.create(params)

      assert actor.data["id"] == activity.data["actor"]
      assert params.object["content"] == activity.object.data["content"]

      assert {:ok, post} =
               {:ok, activity.pointer}
               |> repo().maybe_preload(:post_content)

      assert post.post_content.html_body =~ params.object["content"]

      assert Bonfire.Social.FeedLoader.feed_contains?(:remote, post)

      refute Bonfire.Social.FeedLoader.feed_contains?(:notifications, post,
               current_user: recipient
             )

      # debug(feed_entry)
    end

    # dated by `ActivityPub.Utils.published_at/2`: what we fetched from its origin keeps its date however old; a delivery only within a range, so a sender cannot float or bury a post with a date it chose
    test "creates a Post for a Note fetched from its origin with the Note's published date, however old" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      recipient = fake_user!()
      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      to = [
        recipient_actor,
        ActivityPub.Config.public_uri()
      ]

      params = remote_activity_json(actor, to)

      {:ok, activity} = ActivityPub.create(params, already_fetched: true)

      assert actor.data["id"] == activity.data["actor"]
      assert params.object["content"] == activity.object.data["content"]

      assert {:ok, post} =
               {:ok, activity.pointer}
               |> repo().maybe_preload(:post_content)

      assert post.post_content.html_body =~ params.object["content"]

      assert activity =
               Bonfire.Social.FeedLoader.feed_contains?(:remote, post,
                 current_user: recipient,
                 return: :activity
               )

      date =
        activity.object_id
        |> DatesTimes.date_from_pointer()
        |> DateTime.to_iso8601()
        # it has sprouted a milliseconds field and won't print identically
        |> String.replace(".000", "")

      assert date == params.object["published"]
    end

    test "creates a Post for a Note delivered with an old published date dated when it was received" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      recipient = fake_user!()
      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      params = remote_activity_json(actor, [recipient_actor, ActivityPub.Config.public_uri()])

      {:ok, activity} = ActivityPub.create(params, from_inbox: true)

      assert {:ok, post} = {:ok, activity.pointer}

      date = DatesTimes.date_from_pointer(post.id)

      assert abs(DateTime.diff(date, DateTime.utc_now(), :millisecond)) < to_timeout(minute: 1),
             "dated #{inspect(date)}, not when received, for a delivery published #{params.object["published"]}"
    end

    test "creates a reply for an incoming note" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      recipient = fake_user!()
      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      to = [
        recipient_actor.ap_id,
        ActivityPub.Config.public_uri()
      ]

      params = remote_activity_json(actor, to)

      {:ok, activity} = ActivityPub.create(params)

      assert {:ok, post} = {:ok, activity.pointer}

      reply_object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "content" => "content",
        "type" => "Note",
        "inReplyTo" => activity.object.data["id"]
      }

      reply_params = %{
        actor: actor,
        object: reply_object,
        to: to,
        context: nil
      }

      {:ok, reply_activity} = ActivityPub.create(reply_params)

      assert {:ok, reply} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(reply_activity)

      assert reply.replied.reply_to_id == post.id
    end

    test "a cached Note not yet linked to a Post is created as authored by its attributedTo, not the service character" do
      {:ok, author} =
        Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_and_create_by_uri(@remote_actor)

      {:ok, actor} = ActivityPub.Actor.get_cached(ap_id: @remote_actor)

      note_id = @remote_instance <> "/pub/" <> Needle.UID.generate()

      # stored the way an inbox job stores it before the adapter has created and linked the Post, which is what a concurrent job (eg. a relay's `Announce` of the same Note) sees when it resolves the Note
      {:ok, _} =
        ActivityPub.Object.insert(
          %{
            "type" => "Create",
            "actor" => actor.ap_id,
            "to" => [ActivityPub.Config.public_uri()],
            "object" => %{
              "id" => note_id,
              "type" => "Note",
              "content" => "content",
              "attributedTo" => actor.ap_id,
              "to" => [ActivityPub.Config.public_uri()],
              "published" => "2015-02-10T15:00:00Z"
            }
          },
          false
        )

      {:ok, note} = ActivityPub.Object.get_cached(ap_id: note_id)
      assert %{is_object: true, local: false, pointer_id: nil} = note

      assert {:ok, post} = Bonfire.Federate.ActivityPub.AdapterUtils.return_pointable(note)

      assert repo().maybe_preload(post, :created).created.creator_id == author.id
    end

    test "a Note ingested by two jobs at once (eg. its Create and a relay's Announce of it) creates one Post" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)

      create_id = @remote_instance <> "/pub/" <> Needle.UID.generate()
      note_id = @remote_instance <> "/pub/" <> Needle.UID.generate()

      {:ok, _} =
        ActivityPub.Object.insert(
          %{
            "id" => create_id,
            "type" => "Create",
            "actor" => actor.ap_id,
            "to" => [ActivityPub.Config.public_uri()],
            "object" => %{
              "id" => note_id,
              "type" => "Note",
              "content" => "content",
              "attributedTo" => actor.ap_id,
              "to" => [ActivityPub.Config.public_uri()],
              "published" => "2015-02-10T15:00:00Z"
            }
          },
          false
        )

      {:ok, create} = ActivityPub.Object.get_cached(ap_id: create_id)
      {:ok, note} = ActivityPub.Object.get_cached(ap_id: note_id)

      # hold each job at the "does this Note already exist locally?" check until the other reaches it too (or a timeout passes), so both check before either has created the Post, as happened on prod
      test_pid = self()

      Repatch.patch(Bonfire.Common.Needles, :exists?, [mode: :shared], fn filters, opts ->
        if filters == note_id do
          send(test_pid, {:at_exists_check, self()})

          receive do
            :go -> :ok
          after
            2_000 -> :ok
          end
        end

        Repatch.real(Bonfire.Common.Needles, :exists?, [filters, opts])
      end)

      # the inbox job handling the Create
      create_job =
        Task.async(fn -> Bonfire.Federate.ActivityPub.Incoming.receive_activity(create) end)

      # the relay's Announce job resolving the same Note
      announce_job =
        Task.async(fn -> Bonfire.Federate.ActivityPub.AdapterUtils.return_pointable(note) end)

      for pid <- await_exists_checks(2, 2_000), do: send(pid, :go)

      assert {:ok, %{id: created_id}} = Task.await(create_job, 30_000)
      assert {:ok, %{id: resolved_id}} = Task.await(announce_job, 30_000)

      assert resolved_id == created_id
    end

    test "creates a private reply for an incoming public note" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      recipient = fake_user!()
      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      to = [
        recipient_actor.ap_id,
        ActivityPub.Config.public_uri()
      ]

      params = remote_activity_json(actor, to)

      {:ok, activity} = ActivityPub.create(params)

      assert {:ok, post} = {:ok, activity.pointer}

      to = [
        recipient_actor.ap_id
      ]

      reply_object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "content" => "content",
        "type" => "Note",
        "inReplyTo" => activity.object.data["id"]
      }

      reply_params = %{
        actor: actor,
        object: reply_object,
        to: to,
        context: nil
      }

      {:ok, reply_activity} = ActivityPub.create(reply_params)

      assert {:ok, %Bonfire.Data.Social.Post{} = reply} =
               Bonfire.Federate.ActivityPub.Incoming.receive_activity(reply_activity)

      assert reply.replied.reply_to_id == post.id
    end

    test "does not set public circle for remote objects not addressed to AP public URI" do
      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
      recipient = fake_user!()
      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      to = [
        recipient_actor.ap_id
      ]

      params = remote_activity_json(actor, to)

      {:ok, activity} = ActivityPub.create(params)

      assert actor.data["id"] == activity.data["actor"]
      assert params.object["content"] == activity.object.data["content"]

      assert {:ok, post} = {:ok, activity.pointer}

      assert Bonfire.Boundaries.Circles.circles()[:guest] not in Bonfire.Social.FeedActivities.feeds_for_activity(
               post.activity
             )
    end

    test "object is cached after post creation" do
      user = fake_user!()
      attrs = %{post_content: %{html_body: "cache test"}}

      {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "public")
      {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)
      pointer_id = post.id

      assert ap_activity.object.pointer_id == pointer_id
      ap_id = ap_activity.object.data["id"]

      # Check that the cachex keys exist (true = present in cache, false = would hit DB)
      key_pointer = ActivityPub.Utils.ap_cache_key(:pointer, pointer_id)
      key_ap_id = ActivityPub.Utils.ap_cache_key(:ap_id, ap_id)

      assert {:ok, true} = Cachex.exists?(:ap_object_cache, key_pointer)
      assert {:ok, true} = Cachex.exists?(:ap_object_cache, key_ap_id)

      # Double check via get_cached (should hit cache or DB)
      assert {:ok, _object} = ActivityPub.Object.get_cached(pointer: pointer_id)
      assert {:ok, _object} = ActivityPub.Object.get_cached(ap_id: ap_id)
    end

    test "GH #1754 - hashtag link in AP content preserves rel=tag so Mastodon skips link preview" do
      user = fake_user!()

      {:ok, post} =
        Posts.publish(
          current_user: user,
          post_attrs: %{post_content: %{html_body: "post with #bonfire hashtag"}},
          boundary: "public"
        )

      {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)
      content = ap_activity.object.data["content"]

      assert content =~ ~r/rel="[^"]*\btag\b/,
             "Expected hashtag link to carry rel=tag in AP content, got: #{content}"
    end

    test "an HTML body that starts with a tag keeps its hashtag link and its rel in the AP content, without a script" do
      user = fake_user!()

      {:ok, post} =
        Posts.publish(
          current_user: user,
          post_attrs: %{
            post_content: %{html_body: "<p>post with #bonfire hashtag</p><script>x()</script>"}
          },
          boundary: "public"
        )

      {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)
      content = ap_activity.object.data["content"]

      # the positive first, so empty content cannot pass the refute below
      assert content =~ ~r/<a [^>]*href=[^>]*>#?<?[^<]*bonfire/i,
             "Expected the hashtag as a link in AP content, got: #{content}"

      assert content =~ ~r/rel="[^"]*\btag\b/,
             "Expected hashtag link to carry rel=tag in AP content, got: #{content}"

      refute content =~ "<script"
    end

    test "GH #1754 - mention AP tag name has @ prefix as Mastodon expects" do
      me = fake_user!()
      mentioned = fake_user!()

      {:ok, post} =
        Posts.publish(
          current_user: me,
          post_attrs: %{
            post_content: %{html_body: "hey @#{mentioned.character.username}"}
          },
          boundary: "public"
        )

      {:ok, ap_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)
      tags = ap_activity.object.data["tag"] || []
      mention = Enum.find(tags, &(&1["type"] == "Mention"))

      assert mention, "Expected a Mention tag in AP object, got tags: #{inspect(tags)}"

      assert String.starts_with?(mention["name"], "@"),
             "Expected mention name to start with @, got: #{inspect(mention["name"])}"
    end
  end

  # the pids of up to `count` processes that reached the patched exists? check within `timeout`
  defp await_exists_checks(count, timeout, pids \\ [])
  defp await_exists_checks(count, _timeout, pids) when length(pids) == count, do: pids

  defp await_exists_checks(count, timeout, pids) do
    receive do
      {:at_exists_check, pid} -> await_exists_checks(count, timeout, [pid | pids])
    after
      timeout -> pids
    end
  end
end
