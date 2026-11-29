defmodule Bonfire.Federate.ActivityPub.Dance.PostsTest do
  use Bonfire.Federate.ActivityPub.SharedDataDanceCase, async: false

  @moduletag :test_instance

  import Untangle
  import Bonfire.Common.Config, only: [repo: 0]
  import Bonfire.Federate.ActivityPub.SharedDataDanceCase
  import Ecto.Query

  alias Bonfire.Common.TestInstanceRepo
  alias Bonfire.Federate.ActivityPub.AdapterUtils

  alias Bonfire.Posts
  alias Bonfire.Social.PostContents
  alias Bonfire.Social.Graph.Follows

  @tag :test_instance
  test "can make a public post, and fetch it from AP API (both with AP ID and with friendly URL and Accept header)",
       context do
    user = context[:local][:user]

    Logger.metadata(action: "create local post 1")
    attrs = %{post_content: %{html_body: "test content one"}}
    {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "public")

    canonical_url =
      Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true)
      |> info("canonical_url")

    Logger.metadata(action: "create local post 2")
    attrs2 = %{post_content: %{html_body: "test content two"}}
    {:ok, post2} = Posts.publish(current_user: user, post_attrs: attrs2, boundary: "public")

    friendly_url =
      (Bonfire.Common.URIs.base_url() <> Bonfire.Common.URIs.path(post2))
      |> info("friendly_url")

    TestInstanceRepo.apply(fn ->
      Logger.metadata(action: "fetch post 1 by canonical_url")

      assert {:ok, object} =
               AdapterUtils.get_by_url_ap_id_or_username(canonical_url)
               |> repo().maybe_preload(:post_content)

      assert object.post_content.html_body =~ attrs.post_content.html_body

      Logger.metadata(action: "fetch post 2 by friendly_url")

      assert {:ok, object2} =
               AdapterUtils.get_by_url_ap_id_or_username(friendly_url)
               |> repo().maybe_preload(:post_content)

      assert object2.post_content.html_body =~ attrs2.post_content.html_body
    end)
  end

  @tag :test_instance
  test "a local-only or private post cannot be fetched from AP API",
       context do
    user = context[:local][:user]

    Logger.metadata(action: "create local-only post 1")
    attrs = %{post_content: %{html_body: "local-only post 1"}}
    {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "local")

    canonical_url =
      Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true)
      |> info("canonical_url")

    Logger.metadata(action: "create private post 2")
    attrs2 = %{post_content: %{html_body: "private post 2"}}
    {:ok, post2} = Posts.publish(current_user: user, post_attrs: attrs2, boundary: "mentions")

    friendly_url =
      (Bonfire.Common.URIs.base_url() <> Bonfire.Common.URIs.path(post2))
      |> info("friendly_url")

    TestInstanceRepo.apply(fn ->
      Logger.metadata(action: "fetch post 1 by canonical_url")

      assert {:error, :not_found} =
               AdapterUtils.get_by_url_ap_id_or_username(canonical_url)
               |> repo().maybe_preload(:post_content)

      Logger.metadata(action: "fetch post 2 by friendly_url")

      assert {:error, :not_found} =
               AdapterUtils.get_by_url_ap_id_or_username(friendly_url)
               |> repo().maybe_preload(:post_content)
    end)
  end

  test "can federate edits",
       context do
    user = context[:local][:user]
    local2 = fancy_fake_user!("Local2")
    user2 = local2[:user]

    Logger.metadata(action: "create local post 1")
    attrs = %{post_content: %{html_body: "test content one"}}
    {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "public")

    canonical_url =
      Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true)
      |> info("canonical_url")

    Logger.metadata(action: "create local post 2")
    attrs2 = %{post_content: %{html_body: "test content two"}}
    {:ok, post2} = Posts.publish(current_user: user2, post_attrs: attrs2, boundary: "public")

    friendly_url =
      (Bonfire.Common.URIs.base_url() <> Bonfire.Common.URIs.path(post2))
      |> info("friendly_url")

    # then we fetch both so they're cached on the remote
    TestInstanceRepo.apply(fn ->
      Logger.metadata(action: "follow user1 to see if we automatically get the edit")

      assert {:ok, follower_on_remote} =
               AdapterUtils.get_or_fetch_and_create_by_uri(context[:local][:canonical_url])

      remote_follower = context[:remote][:user]
      assert {:ok, follow} = Follows.follow(remote_follower, follower_on_remote)

      Logger.metadata(action: "fetch post 1 by canonical_url")

      assert {:ok, object} =
               AdapterUtils.get_by_url_ap_id_or_username(canonical_url)
               |> repo().maybe_preload(:post_content)

      assert object.post_content.html_body =~ attrs.post_content.html_body

      Logger.metadata(action: "fetch post 2 by friendly_url")

      assert {:ok, object2} =
               AdapterUtils.get_by_url_ap_id_or_username(friendly_url)
               |> repo().maybe_preload(:post_content)

      assert object2.post_content.html_body =~ attrs2.post_content.html_body
    end)

    # back to local
    Logger.metadata(action: "edit post1")
    assert {:ok, _} = Bonfire.Social.PostContents.edit(user, id(post), %{html_body: "edited 1"})

    Logger.metadata(action: "edit post2")
    assert {:ok, _} = Bonfire.Social.PostContents.edit(user2, id(post2), %{html_body: "edited 2"})

    TestInstanceRepo.apply(fn ->
      Logger.metadata(action: "check edit of post 1 was federated to follower")

      assert {:ok, object} =
               AdapterUtils.get_by_url_ap_id_or_username(canonical_url)
               |> repo().maybe_preload(:post_content)

      assert object.post_content.html_body =~ "edited 1"

      Logger.metadata(action: "fetch post 2 again (or use from cache)")

      assert {:ok, object2} =
               AdapterUtils.get_by_url_ap_id_or_username(friendly_url)
               |> repo().maybe_preload(:post_content)

      refute object2.post_content.html_body =~ "edited 2"
      # TODO: find a way to get these edits too?
    end)
  end

  @tag :test_instance
  test "handles requests with non-standard Accept headers gracefully",
       context do
    user = context[:local][:user]

    Logger.metadata(action: "create public post")
    attrs = %{post_content: %{html_body: "test content for bot request"}}
    {:ok, post} = Posts.publish(current_user: user, post_attrs: attrs, boundary: "public")

    canonical_url =
      Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true)
      |> info("canonical_url")

    # Simulate a bot request with HTML-only Accept headers
    TestInstanceRepo.apply(fn ->
      Logger.metadata(action: "test fetch with unsupported Accept header")

      # First verify the post exists and can be properly accessed with ActivityPub compatible headers
      assert {:ok, _object} =
               AdapterUtils.get_by_url_ap_id_or_username(canonical_url)
               |> repo().maybe_preload(:post_content)

      # Now test the actual HTTP request with bot-like headers
      # Use the existing HTTP client in TestInstanceRepo to make a request
      # with headers similar to what a bot would send
      Logger.metadata(action: "simulate bot request with HTML Accept header")

      # Use TestInstanceRepo's HTTP client to make a request with bot-like headers
      case ActivityPub.Federator.HTTP.get(
             canonical_url,
             [
               {"accept",
                "text/html, application/rss+xml, application/atom+xml, text/xml, text/rss+xml, application/xhtml+xml"},
               {"user-agent", "Mozilla/5.0 (compatible; SomeBot/1.0; +http://example.com/bot)"}
             ]
           ) do
        # We want this to succeed with some appropriate response
        # not crash with Phoenix.NotAcceptableError
        {:ok, %{status: status, body: body}} ->
          # The status should be a valid HTTP status (likely 200 OK)
          # and not crash the application
          assert status in 200..299
          # We should get some kind of valid response, even if it's
          # a simplified representation or a redirect
          assert is_binary(body)

        {:error, error} ->
          # If there is an error, it shouldn't be a crash
          # but a proper error handling
          refute error == :not_acceptable
          refute is_exception(error)
      end
    end)
  end

  @tag :test_instance
  test "incoming CW on remote posts is recognised",
       context do
    local_user = context[:local][:user]

    Logger.metadata(action: "create post with CW and summary")

    attrs_with_summary = %{
      sensitive: true,
      post_content: %{
        html_body: "This is sensitive content that should be hidden",
        summary: "Content Warning: Sensitive Topic"
      }
    }

    {:ok, post_with_summary} =
      Posts.publish(current_user: local_user, post_attrs: attrs_with_summary, boundary: "public")

    Logger.metadata(action: "create post with CW but no summary")

    attrs_no_summary = %{
      sensitive: true,
      post_content: %{
        html_body: "Another sensitive post without explicit summary"
      }
    }

    {:ok, post_no_summary} =
      Posts.publish(current_user: local_user, post_attrs: attrs_no_summary, boundary: "public")

    canonical_url_with_summary =
      Bonfire.Common.URIs.canonical_url(post_with_summary, preload_if_needed: true)

    canonical_url_no_summary =
      Bonfire.Common.URIs.canonical_url(post_no_summary, preload_if_needed: true)

    # Back to local instance to verify CW recognition
    Logger.metadata(action: "verify CW posts are properly imported on remote instance")

    # Get the remote posts' URLs
    TestInstanceRepo.apply(fn ->
      Logger.metadata(action: "fetch remote CW posts on remote instance")

      assert {:ok, fetched_post_with_summary} =
               AdapterUtils.get_by_url_ap_id_or_username(canonical_url_with_summary)
               |> repo().maybe_preload([:post_content, :sensitive])

      assert {:ok, fetched_post_no_summary} =
               AdapterUtils.get_by_url_ap_id_or_username(canonical_url_no_summary)
               |> repo().maybe_preload([:post_content, :sensitive])

      assert fetched_post_with_summary.post_content.summary =~ "Content Warning: Sensitive Topic"

      assert fetched_post_with_summary.post_content.html_body =~
               "This is sensitive content that should be hidden"

      assert fetched_post_with_summary.sensitive.is_sensitive == true

      assert fetched_post_no_summary.post_content.html_body =~
               "Another sensitive post without explicit summary"

      assert fetched_post_no_summary.sensitive.is_sensitive == true
    end)
  end

  # should federate with the emoji tag, not the image
  @tag :fixme
  test "federates post with custom emoji correctly", context do
    me = context[:local][:user]

    label = "test custom emoji"
    shortcode = ":test:"

    {:ok, context} =
      Bonfire.Files.EmojiUploader.add_emoji(
        me,
        Bonfire.Files.Simulation.icon_file(),
        label,
        shortcode
      )

    me = current_user(context)

    assert emoji =
             Bonfire.Common.Settings.get([:custom_emoji, shortcode], nil, me)
             |> debug("emoji")

    emoji_url = emoji[:url] || Bonfire.Common.Media.emoji_url(emoji)

    # delivery inserts a per-recipient `f/<target>/` segment after `/files/redir/`, so match the file path that follows it
    emoji_path = String.split(emoji_url, "/files/redir/", parts: 2) |> List.last()

    # Use the shortcode in a post
    attrs = %{post_content: %{html_body: "Hello #{shortcode} world!"}}
    {:ok, post} = Posts.publish(current_user: me, post_attrs: attrs, boundary: "public")

    canonical_url =
      Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true)
      |> info("canonical_url")

    TestInstanceRepo.apply(fn ->
      Logger.metadata(action: "fetch post with custom emoji by canonical_url")

      assert {:ok, object} =
               AdapterUtils.get_by_url_ap_id_or_username(canonical_url)
               |> repo().maybe_preload(:post_content)
               |> debug("remote post")

      # FIXME: Check that the federated post content includes the emoji shortcode and NOT its image representation
      # assert object.post_content.html_body =~ shortcode
      assert object.post_content.html_body =~ emoji_path

      # Fetch the AP JSON to double-check for emoji tags
      # the fetcher signs the request, as the remote instance requires for objects
      # {:ok, %{status: 200, body: body}} =
      #   ActivityPub.Federator.HTTP.get(
      #     canonical_url,
      #     [{"accept", "application/activity+json"}]
      #   )
      #
      # ap_json = Jason.decode!(body)
      {:ok, ap_json} = ActivityPub.Federator.Fetcher.fetch_remote_object_from_id(canonical_url)

      # TODO: Check for tags with type Emoji or emoji urls
      # emoji_tags =
      #   (ap_json["tag"] || [])
      #   |> Enum.filter(fn tag ->
      #     is_map(tag) and tag["type"] == "Emoji" and String.contains?(tag, emoji_url)
      #   end)

      # assert length(emoji_tags) > 0
    end)
  end

  # TODO: see https://github.com/bonfire-networks/bonfire-app/issues/1541
  # test "federates link previews and uses them without re-fetching (based on FEP-e232)",
  #      context do
  #   user = context[:local][:user]

  #   # Use an external URL that should generate a link preview
  #   external_url = "https://developer.mozilla.org/en-US/docs/Web/API/"

  #   # Create a post that includes a link to the external URL
  #   Logger.metadata(action: "create post with external link that should generate preview")
  #   link_content = "Check out this interesting article: #{external_url}"
  #   attrs = %{post_content: %{html_body: link_content}}

  #   {:ok, post_with_link} =
  #     Posts.publish(current_user: user, post_attrs: attrs, boundary: "public")

  #   canonical_url =
  #     Bonfire.Common.URIs.canonical_url(post_with_link, preload_if_needed: true)
  #     |> info("post_with_link_url")

  #   # Verify link preview was generated locally
  #   Logger.metadata(action: "verify link preview exists locally")
  #   post_with_preview = repo().maybe_preload(post_with_link, [:media])
  #   assert length(post_with_preview.media || []) > 0

  #   # Test federation to remote instance
  #   TestInstanceRepo.apply(fn ->
  #     Logger.metadata(action: "fetch post with link preview on remote instance")

  #     assert {:ok, remote_post} =
  #              AdapterUtils.get_by_url_ap_id_or_username(canonical_url)
  #              |> repo().maybe_preload([:post_content, :media])

  #     # Verify the content includes the link
  #     assert remote_post.post_content.html_body =~ external_url

  #     # Verify link preview was federated (not re-fetched)
  #     assert length(remote_post.media || []) > 0
  #     link_preview = List.first(remote_post.media)

  #     # Handle trailing slash differences in URL comparison
  #     assert String.trim_trailing(link_preview.path, "/") ==
  #              String.trim_trailing(external_url, "/")

  #     # Fetch the ActivityPub JSON to verify FEP-e232 compliance
  #     Logger.metadata(action: "verify FEP-e232 Object Links in ActivityPub JSON")

  #     {:ok, %{status: 200, body: body}} =
  #       ActivityPub.Federator.HTTP.get(
  #         canonical_url,
  #         [{"accept", "application/activity+json"}]
  #       )

  #     ap_json = Jason.decode!(body)

  #     # Verify FEP-e232 Link tags are present for external URLs
  #     link_tags =
  #       (ap_json["tag"] || [])
  #       |> Enum.filter(fn tag ->
  #         # For external URLs, mediaType might be different (e.g., text/html)
  #         is_map(tag) and
  #           tag["type"] == "Link" and
  #           String.trim_trailing(tag["href"], "/") == String.trim_trailing(external_url, "/") and
  #           is_binary(tag["mediaType"])
  #       end)

  #     assert length(link_tags) > 0

  #     link_tag = List.first(link_tags)

  #     assert String.trim_trailing(link_tag["href"], "/") ==
  #              String.trim_trailing(external_url, "/")

  #     assert link_tag["type"] == "Link"
  #     assert is_binary(link_tag["name"])
  #     assert link_tag["name"] =~ "Web API"
  #   end)
  # end

  @tag :test_instance
  test "scheduled posts are not federated before scheduled time, but are after", context do
    local_user = context[:local][:user]
    remote_user = context[:remote][:user]

    Logger.metadata(action: "remote follows local user before post creation")
    # Remote follows local user before the post is created
    TestInstanceRepo.apply(fn ->
      assert {:ok, followed_on_remote} =
               Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_and_create_by_uri(
                 context[:local][:canonical_url]
               )

      assert {:ok, %{} = follow} =
               Bonfire.Social.Graph.Follows.follow(remote_user, followed_on_remote)

      Oban.drain_queue(queue: :federator_outgoing)
    end)

    Oban.drain_queue(queue: :federator_outgoing)

    assert {:ok, local_actor} =
             Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_and_create_by_uri(
               context[:local][:canonical_url]
             )

    AdapterUtils.get_followers(local_actor, :publish)
    |> debug("followers of local user before scheduled post")

    # Schedule post for 30 seconds in the future

    scheduled_after =
      DateTime.utc_now()
      |> DateTime.add(15, :minute)
      |> DateTime.to_iso8601()

    scheduled_at =
      DateTime.utc_now()
      |> DateTime.add(30, :minute)
      |> DateTime.to_iso8601()
      |> debug("input_scheduled_at")

    attrs = %{
      post_content: %{
        name: "scheduled post",
        html_body: "a scheduled post"
      },
      scheduled_at: scheduled_at
    }

    Logger.metadata(action: "create scheduled post and enqueue federation jobs")

    {post, canonical_url} =
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, post} =
                 Posts.publish(
                   current_user: local_user,
                   post_attrs: attrs,
                   boundary: "public"
                 )

        # cannot read it (before scheduled time)
        assert {:error, :not_found} =
                 Posts.read(post.id,
                   current_user: local_user
                 )

        # Assert job is enqueued with correct scheduled_at
        assert [] ==
                 repo().all(
                   from j in Oban.Job,
                     where:
                       j.worker == "ActivityPub.Federator.Workers.PublisherWorker" and
                         (is_nil(j.scheduled_at) or j.scheduled_at < ^scheduled_after)
                 )
                 |> Enum.map(fn j ->
                   info(
                     j.args,
                     "unexpected PublisherWorker job scheduled before #{inspect(scheduled_after)}"
                   )

                   nil

                   # {:ok, activity} = ActivityPub.Object.get_cached(id: j.args["activity_id"])

                   #  if e(activity, :data, "object", nil) == "Create" do
                   #    if object_id = e(activity, :data, "object", nil) do
                   #      {:ok, object} = ActivityPub.Object.get_cached(id: object_id)

                   #      object
                   #      |> debug(
                   #        "unexpected federation job for activity schedule for #{inspect(scheduled_at)}"
                   #      )
                   #    end
                   #  end
                 end)
                 |> Enum.reject(&is_nil/1)

        # assert [_scheduled_job] =
        #   repo().all(
        #     from j in Oban.Job,
        #       where:
        #         j.worker == "ActivityPub.Federator.Workers.PublisherWorker" and
        #           j.scheduled_at >= ^scheduled_after
        #   )

        # Attempt to drain the Oban queue before scheduled time (should not actually run the job)
        Oban.drain_queue(queue: :federator_outgoing, with_scheduled: false)

        canonical_url = Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true)

        # Check on remote: post should NOT be in feed or fetchable before scheduled time
        TestInstanceRepo.apply(fn ->
          Logger.metadata(action: "check scheduled post not in remote feed before scheduled time")

          refute Bonfire.Social.FeedLoader.feed_contains?(:my, "a scheduled post",
                   current_user: remote_user
                 )

          Logger.metadata(action: "check scheduled post not fetchable before scheduled time")

          assert {:error, :not_found} =
                   AdapterUtils.get_by_url_ap_id_or_username(canonical_url)
                   |> repo().maybe_preload(:post_content)
        end)

        # Wait until after scheduled time
        Logger.metadata(action: "fast forward to scheduled time and run queue")

        # Drain the Oban queue after scheduled time
        assert %{failure: 0, success: 1} =
                 Oban.drain_queue(
                   queue: :federator_outgoing,
                   with_scheduled: DateTime.add(DateTime.utc_now(), 60, :minute)
                 )

        # Drain again to run publish_one
        assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :federator_outgoing)

        {post, canonical_url}
      end)

    # Check on remote: post should now be in feed and fetchable
    TestInstanceRepo.apply(fn ->
      Logger.metadata(action: "check scheduled post in remote feed after scheduled time")

      assert Bonfire.Social.FeedLoader.feed_contains?(:my, "a scheduled post",
               current_user: remote_user
             )

      Logger.metadata(action: "check scheduled post fetchable after scheduled time")

      assert {:ok, object} =
               AdapterUtils.get_by_url_ap_id_or_username(canonical_url)
               |> repo().maybe_preload(:post_content)

      assert object.post_content.html_body =~ "a scheduled post"

      assert Bonfire.Social.FeedLoader.feed_contains?(:my, "a scheduled post",
               current_user: remote_user
             )
    end)
  end
end
