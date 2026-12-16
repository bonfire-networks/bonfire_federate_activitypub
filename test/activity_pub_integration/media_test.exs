defmodule Bonfire.Federate.ActivityPub.MediaTest do
  use Bonfire.Federate.ActivityPub.ConnCase, async: false
  import Tesla.Mock

  # these tests check what is served, not who may fetch it (that is `signed_fetch_public_actors_test.exs`), so they fetch unsigned, with signed fetches not required
  setup do
    previous = Application.get_env(:activity_pub, :reject_unsigned)
    Application.put_env(:activity_pub, :reject_unsigned, false)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:activity_pub, :reject_unsigned),
        else: Application.put_env(:activity_pub, :reject_unsigned, previous)
    end)
  end

  alias Bonfire.Posts
  # use Bonfire.Common.Repo

  setup_all do
    mock_global(fn
      %{method: :get, url: "https://mocked.local/users/karen"} ->
        json(Simulate.actor_json("https://mocked.local/users/karen"))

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

      env ->
        apply(ActivityPub.Test.HttpRequestMock, :request, [env])
    end)

    :ok
  end

  describe "supports outgoing" do
    test "a link/article Media (comments_embed flow) federates with an instance-hosted `id` (not the external `url`)" do
      # Regression: previously no explicit `"id"` was set, so AP normalisation
      # filled `id` from `url` (the external article URL). A remote server
      # (e.g. Mastodon) then dereferences the instance object URL, gets back an
      # object whose `id` is on a different host, and rejects it → broken
      # remote interaction. The `id` must be origin-consistent with the host
      # that serves the object; the external URL stays in `url`.
      user = Bonfire.Me.Fake.fake_user!()
      url = "https://example.com/some/article"

      {:ok, media} =
        Bonfire.Files.Media.insert(
          user,
          url,
          %{media_type: "link", size: 0},
          %{url: url, media_type: "link", metadata: %{"label" => "Some Article Title"}}
        )

      assert {:ok, _published} =
               Bonfire.Files.Media.publish(user, media, boundary: "public")

      assert {:ok, %{data: data}} = ActivityPub.Object.get_cached(pointer: media)

      assert data["type"] == "Page"
      assert data["url"] == url

      ap_base = ActivityPub.Utils.ap_base_url()
      assert String.starts_with?(data["id"], ap_base <> "/objects/")
      refute data["id"] == url
    end

    test "the canonical_url of a link Media is its AP id, not the external URL in its path" do
      user = Bonfire.Me.Fake.fake_user!()
      url = "https://example.com/federated/article"

      {:ok, media} =
        Bonfire.Files.Media.insert(user, url, %{media_type: "link", size: 0}, %{
          url: url,
          media_type: "link"
        })

      assert {:ok, _} = Bonfire.Files.Media.publish(user, media, boundary: "public")
      assert {:ok, %{data: data}} = ActivityPub.Object.get_cached(pointer: media)

      # remote interaction hands this to the visitor's instance, which must be able to fetch it
      assert Bonfire.Common.URIs.canonical_url(media, preload_if_needed: true) == data["id"]
    end

    test "a public link Media is served as a Page at its AP id, and a local one is not" do
      user = Bonfire.Me.Fake.fake_user!()

      fetch = fn media ->
        {:ok, %{data: %{"id" => ap_id}}} = ActivityPub.Object.get_cached(pointer: media)

        build_conn()
        |> put_req_header("accept", "application/activity+json")
        |> get(URI.parse(ap_id).path)
      end

      public_url = "https://example.com/served/public"

      {:ok, public_media} =
        Bonfire.Files.Media.insert(user, public_url, %{media_type: "link", size: 0}, %{
          url: public_url,
          media_type: "link"
        })

      assert {:ok, _} = Bonfire.Files.Media.publish(user, public_media, boundary: "public")

      conn = fetch.(public_media)
      assert conn.status == 200
      assert %{"type" => "Page"} = Jason.decode!(conn.resp_body)

      local_url = "https://example.com/served/local"

      {:ok, local_media} =
        Bonfire.Files.Media.insert(user, local_url, %{media_type: "link", size: 0}, %{
          url: local_url,
          media_type: "link"
        })

      assert {:ok, _} = Bonfire.Files.Media.publish(user, local_media, boundary: "local")

      case ActivityPub.Object.get_cached(pointer: local_media) do
        {:ok, _} -> refute fetch.(local_media).status == 200
        # never stored as an AP object, so there is nothing to serve
        {:error, :not_found} -> :ok
      end
    end

    test "a public Media is addressed publicly" do
      user = Bonfire.Me.Fake.fake_user!()
      url = "https://example.com/public/article"

      {:ok, media} =
        Bonfire.Files.Media.insert(user, url, %{media_type: "link", size: 0}, %{
          url: url,
          media_type: "link"
        })

      assert {:ok, _} = Bonfire.Files.Media.publish(user, media, boundary: "public")
      assert {:ok, %{data: data}} = ActivityPub.Object.get_cached(pointer: media)

      assert ActivityPub.Config.public_uri() in List.wrap(data["to"])
    end

    test "a Media published with a non-public boundary is NOT addressed publicly" do
      user = Bonfire.Me.Fake.fake_user!()
      url = "https://example.com/private/article"

      {:ok, media} =
        Bonfire.Files.Media.insert(user, url, %{media_type: "link", size: 0}, %{
          url: url,
          media_type: "link"
        })

      # `Media.publish/3` is only ever reached for an explicit publish carrying an intentional boundary (the GraphQL caller requires `to_boundary`/`to_circles`), so honouring it here cannot stop non-published media from federating — that never federated in the first place.
      assert {:ok, _} = Bonfire.Files.Media.publish(user, media, boundary: "local")

      refute Bonfire.Boundaries.object_public?(media)

      case ActivityPub.Object.get_cached(pointer: media) do
        {:ok, %{data: data}} ->
          refute ActivityPub.Config.public_uri() in List.wrap(data["to"]),
                 "a non-public Media must not be addressed to the AP public collection, got to: #{inspect(data["to"])}"

        # no recipients to deliver to, so nothing was federated — also acceptable
        {:error, :not_found} ->
          :ok
      end
    end
  end

  describe "supports incoming" do
    test "pixelfed note with image" do
      data =
        "../fixtures/pixelfed-image.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()

      # |> debug("pxxx")

      {:ok, data} = ActivityPub.Federator.Transformer.handle_incoming(data)

      assert {:ok, post} =
               Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)
               |> repo().maybe_preload([:post_content, :media])

      assert post.__struct__ == Bonfire.Data.Social.Post
      # debug(post)
      assert is_binary(e(post, :post_content, :html_body, nil))

      assert match?(
               %{
                 media: [
                   %Bonfire.Files.Media{
                     path:
                       "https://pxscdn.com/public/m/_v2/411/7198ec0c0-99bc91/6CWmVqUJS5Rx/cXZwkROZAkUOQEidxDNxZYlezi5nRBBLy5f2YAm0.jpg"
                   }
                 ]
               },
               post
             )

      # assert doc =
      #          render_stateful(Bonfire.UI.Social.ActivityLive, %{
      #            id: "activity",
      #            object: post
      #          })

      # assert doc
      #        |> debug
    end

    # a guard for what reads the declared size of a remote attachment (as `Bonfire.Files.ap_publish_activity/1` sends it): it is kept in the metadata, and absent when the sender gave none
    test "an attachment's declared `size` is kept in its metadata, and none is made up" do
      data =
        "../fixtures/pixelfed-image.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("attachment", [
          %{
            "type" => "Image",
            "mediaType" => "image/jpeg",
            "url" => "https://example.com/sized.jpg",
            "name" => "With a size",
            "size" => 1234
          },
          %{
            "type" => "Image",
            "mediaType" => "image/jpeg",
            "url" => "https://example.com/unsized.jpg",
            "name" => "Without a size"
          }
        ])

      {:ok, data} = ActivityPub.Federator.Transformer.handle_incoming(data)

      assert {:ok, post} =
               Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)
               |> repo().maybe_preload([:media])

      by_path = Map.new(post.media, &{&1.path, &1})

      assert by_path["https://example.com/sized.jpg"].metadata["size"] == 1234
      refute Map.has_key?(by_path["https://example.com/unsized.jpg"].metadata, "size")
    end

    test "peertube video object" do
      data =
        "../fixtures/peertube-video.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()

      {:ok, data} = ActivityPub.Federator.Transformer.handle_incoming(data)

      assert {:ok, media} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)

      assert media.__struct__ == Bonfire.Files.Media

      assert media.path ==
               "https://peertube.linuxrocks.local/static/web-videos/39a9890f-a115-40c9-a8a4-c4d2d286ef27-1440.mp4"

      assert media.media_type == "video/mp4"

      assert {:ok, _} = Bonfire.Social.Objects.read(media.id)
    end

    test "non-public peertube video object" do
      recipient = fake_user!()
      recipient_actor = ActivityPub.Actor.get_cached!(pointer: recipient.id)

      data =
        "../fixtures/peertube-video.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("to", recipient_actor)

      {:ok, data} = ActivityPub.Federator.Transformer.handle_incoming(data)

      assert {:ok, media} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)

      assert media.__struct__ == Bonfire.Files.Media

      assert media.path ==
               "https://peertube.linuxrocks.local/static/web-videos/39a9890f-a115-40c9-a8a4-c4d2d286ef27-1440.mp4"

      assert media.media_type == "video/mp4"

      assert {:error, _} = Bonfire.Social.Objects.read(media.id)
      assert {:ok, _} = Bonfire.Social.Objects.read(media.id, current_user: recipient)
    end

    test "funkwhale audio object" do
      data =
        "../fixtures/funkwhale_create_audio.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()

      {:ok, data} = ActivityPub.Federator.Transformer.handle_incoming(data)

      assert {:ok, media} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)

      assert media.__struct__ == Bonfire.Files.Media

      assert media.path ==
               "https://funkwhale.local/api/v1/listen/3901e5d8-0445-49d5-9711-e096cf32e515/?upload=42342395-0208-4fee-a38d-259a6dae0871&download=false"

      assert media.media_type == "audio/ogg"

      assert {:ok, _} = Bonfire.Social.Objects.read(media.id)
    end

    test "peertube video that only exposes HLS playlists (mp4s nested in the playlist `tag`) is ingested" do
      # Regression for bonfire-app#1728 / #1774 / #1715. Newer PeerTube versions
      # don't list progressive `.mp4` at the top level of `url` — only the HTML
      # watch page and the HLS master playlist, with the real `video/mp4` links
      # nested in the playlist entry's `tag`. The old extractor returned no media
      # type, so ingestion failed the `media_type: can't be blank` changeset and
      # left an orphaned/untitled object. It must now ingest with a usable type.
      creator = fake_user!()

      base = "https://peertube.linuxrocks.local/static/streaming-playlists/hls/hls-only"
      watch_url = "https://peertube.linuxrocks.local/videos/watch/hls-only"

      object_data = %{
        "id" => watch_url,
        "type" => "Video",
        "name" => "HLS-only PeerTube video",
        "content" => "A video federated by a recent PeerTube version",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"],
        "url" => [
          %{"type" => "Link", "mediaType" => "text/html", "href" => watch_url},
          %{
            "type" => "Link",
            "mediaType" => "application/x-mpegURL",
            "href" => "#{base}/master.m3u8",
            "tag" => [
              %{
                "type" => "Link",
                "mediaType" => "video/mp4",
                "height" => 1080,
                "size" => 57_888_169,
                "href" => "#{base}/hls-only-1080-fragmented.mp4"
              },
              %{
                "type" => "Link",
                "mediaType" => "video/mp4",
                "height" => 720,
                "size" => 45_165_123,
                "href" => "#{base}/hls-only-720-fragmented.mp4"
              }
            ]
          }
        ]
      }

      # Call the Media receive clause directly to isolate the Media-layer fix from
      # the AP transformer's remote actor/object resolution.
      activity = %{
        public: true,
        data: %{"type" => "Create", "to" => ["https://www.w3.org/ns/activitystreams#Public"]}
      }

      assert {:ok, _received} =
               Bonfire.Files.Media.ap_receive_activity(creator, activity, %{
                 public: true,
                 data: object_data
               })
    end

    test "peertube video whose best file is over 2 GiB is ingested with its declared size" do
      # A long 1080p PeerTube video declares a file size beyond the int4 range (2_147_483_647 bytes), which must still be stored
      creator = fake_user!()

      base = "https://peertube.large.local/static/web-videos/large-video"
      watch_url = "https://peertube.large.local/videos/watch/large-video"
      best_href = "#{base}-1080.mp4"

      object_data = %{
        "id" => watch_url,
        "type" => "Video",
        "name" => "A long PeerTube video",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"],
        "url" => [
          %{"type" => "Link", "mediaType" => "text/html", "href" => watch_url},
          %{
            "type" => "Link",
            "mediaType" => "video/mp4",
            "height" => 1080,
            "size" => 4_850_005_788,
            "href" => best_href
          },
          %{
            "type" => "Link",
            "mediaType" => "video/mp4",
            "height" => 720,
            "size" => 2_163_539_225,
            "href" => "#{base}-720.mp4"
          }
        ]
      }

      activity = %{
        public: true,
        data: %{"type" => "Create", "to" => ["https://www.w3.org/ns/activitystreams#Public"]}
      }

      assert {:ok, _received} =
               Bonfire.Files.Media.ap_receive_activity(creator, activity, %{
                 public: true,
                 data: object_data
               })

      assert {:ok, media} = Bonfire.Files.Media.get_by_path(best_href)
      assert media.size == 4_850_005_788
    end

    test "bonfire-style Create{Page} link is received as a link, not an audio/mp3 Media" do
      # Mirrors what `Bonfire.Files.Media.ap_publish_activity/3` emits when
      # comments_embed first creates a Media activity for a link/article:
      # a `Page` object whose `url` is a plain string. This must NOT be
      # hijacked into an `audio/mp3` Media by the Audio receive clause.
      actor_id = "https://mocked.local/users/karen"

      page = %{
        "id" => "https://mocked.local/objects/some-article-media",
        "type" => "Page",
        "actor" => actor_id,
        "attributedTo" => actor_id,
        "name" => "Some Article Title",
        "summary" => "A normal blog article, definitely not audio",
        "url" => "https://example.com/some/article",
        "to" => ["https://www.w3.org/ns/activitystreams#Public"]
      }

      create = %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "type" => "Create",
        "id" => "https://mocked.local/objects/some-article-media/activity",
        "actor" => actor_id,
        "to" => ["https://www.w3.org/ns/activitystreams#Public"],
        "object" => page
      }

      {:ok, data} = ActivityPub.Federator.Transformer.handle_incoming(create)

      assert {:ok, received} =
               Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)
               |> repo().maybe_preload([:post_content, :media])

      # The core regression: never a defaulted audio/mp3 Media
      refute match?(%Bonfire.Files.Media{media_type: "audio/mp3"}, received)

      # A Page without image/audio/video should be saved as a Post (link preview)
      assert received.__struct__ == Bonfire.Data.Social.Post
    end

    test "update activity with media changes - add primary image, remove one attachment, add another" do
      # First, create original post based on pixelfed fixture with 2 attachments
      second_image = %{
        "type" => "Document",
        "mediaType" => "image/png",
        "url" => "https://example.com/image2.png",
        "name" => "Second image"
      }

      original_data =
        "../fixtures/pixelfed-image.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("attachment", [
          %{
            "type" => "Document",
            "mediaType" => "image/jpeg",
            "url" => "https://example.com/image1.jpg",
            "name" => "First image"
          },
          second_image
        ])

      {:ok, original} = ActivityPub.Federator.Transformer.handle_incoming(original_data)

      assert {:ok, original_post} =
               Bonfire.Federate.ActivityPub.Incoming.receive_activity(original)
               |> repo().maybe_preload([:post_content, :media])

      # Verify original post has 2 attachments
      assert length(original_post.media) == 2
      original_urls = original_post.media |> Enum.map(& &1.path) |> Enum.sort()
      assert "https://example.com/image1.jpg" in original_urls
      assert "https://example.com/image2.png" in original_urls

      # Now create Update activity that:
      # - Adds a primary image
      # - Removes image1.jpg 
      # - Keeps image2.png
      # - Adds a new image3.gif

      initial_primary_image = %{
        "type" => "Document",
        "mediaType" => "image/jpeg",
        "url" => "https://example.com/primary.jpg",
        "name" => "Primary image"
      }

      third_image = %{
        "type" => "Document",
        "mediaType" => "image/gif",
        "url" => "https://example.com/image3.gif",
        "name" => "Third image"
      }

      updated_object =
        original_data
        |> Map.put("content", "Updated post with different media")
        |> Map.put("image", initial_primary_image)
        |> Map.put("attachment", [
          # Remove first image
          # Keep second image
          second_image,
          # Add new image
          third_image
        ])

      update_data = %{
        "type" => "Update",
        "id" => "#{original_data["id"]}/update",
        "actor" => original_data["attributedTo"],
        "object" => updated_object
      }

      {:ok, update} = ActivityPub.Federator.Transformer.handle_incoming(update_data)

      assert {:ok, updated_post} =
               Bonfire.Federate.ActivityPub.Incoming.receive_activity(update)
               # forced: the update leaves its media loaded, without the cover flag
               |> repo().maybe_preload(
                 [:post_content, {:media, Bonfire.Files.media_preloader()}],
                 force: true
               )

      # Verify content was updated
      assert updated_post.post_content.html_body =~ "Updated post with different media"

      # Verify updated post has 3 attachments total (primary + 2 attachments)
      assert length(updated_post.media) == 3

      updated_urls = updated_post.media |> Enum.map(& &1.path)

      # Should have primary image
      assert "https://example.com/primary.jpg" in updated_urls

      # Should keep image2.png
      assert "https://example.com/image2.png" in updated_urls

      # Should have new image3.gif
      assert "https://example.com/image3.gif" in updated_urls

      # Should NOT have image1.jpg (removed)
      refute "https://example.com/image1.jpg" in updated_urls

      # Check which image is marked as primary
      {primary_image, other_images} = Bonfire.Files.split_primary_image(updated_post.media)
      assert primary_image.path == "https://example.com/primary.jpg"
      assert length(other_images) == 2

      # Third step: Replace the primary image with a *new* one

      fourth_image = %{
        "type" => "Document",
        "mediaType" => "image/gif",
        "url" => "https://example.com/image4.gif",
        "name" => "Fourth image"
      }

      second_update_object =
        updated_object
        |> Map.put("content", "New update with new image as primary")
        # Move image2 to primary
        |> Map.put("image", fourth_image)
        # Keep existing attachments
        |> Map.put("attachment", [
          initial_primary_image,
          third_image
        ])

      second_update_data = %{
        "type" => "Update",
        "id" => "#{original_data["id"]}/update2",
        "actor" => original_data["attributedTo"],
        "object" => second_update_object
      }

      {:ok, second_update} = ActivityPub.Federator.Transformer.handle_incoming(second_update_data)

      assert {:ok, final_post} =
               Bonfire.Federate.ActivityPub.Incoming.receive_activity(second_update)
               # forced: the update leaves its media loaded, without the cover flag
               |> repo().maybe_preload(
                 [:post_content, {:media, Bonfire.Files.media_preloader()}],
                 force: true
               )

      # Verify content was updated again
      assert final_post.post_content.html_body =~ "New update with new image as primary"

      # Verify final post still has 3 attachments 
      assert length(final_post.media) == 3

      final_urls = final_post.media |> Enum.map(& &1.path)

      # Check which image is marked as primary in the final update
      {primary_image, final_other_images} = Bonfire.Files.split_primary_image(final_post.media)
      assert primary_image.path == "https://example.com/image4.gif"

      # Verify the other images are now attachments
      final_other_urls = final_other_images |> Enum.map(& &1.path)
      # old primary still there as a normal attachment
      assert "https://example.com/primary.jpg" in final_other_urls
      # Should keep image3.gif as attachment
      assert "https://example.com/image3.gif" in final_other_urls

      # FIXME: Final step: Make the *existing* second_image the primary image (move from attachment to primary)
      # third_update_object = 
      #   second_update_data
      #   |> Map.put("content", "Final update with image2 as primary")
      #   |> Map.put("image", second_image)  # Move image2 to primary
      #     # Keep existing attachments
      #   |> Map.put("attachment", [
      #     initial_primary_image, 
      #     third_image,
      #     fourth_image
      #   ])

      # third_update_data = %{
      #   "type" => "Update",
      #   "id" => "#{original_data["id"]}/update2",
      #   "actor" => original_data["attributedTo"],
      #   "object" => third_update_object
      # }

      # {:ok, third_update} = ActivityPub.Federator.Transformer.handle_incoming(third_update_data)

      # assert {:ok, final_post} =
      #          Bonfire.Federate.ActivityPub.Incoming.receive_activity(third_update)
      #          |> repo().maybe_preload([:post_content, :media])

      #          # Verify content was updated again
      # assert final_post.post_content.html_body =~ "Final update with image2 as primary"

      # # Verify final post still has 3 attachments 
      # assert length(final_post.media) == 3

      # final_urls = final_post.media |> Enum.map(&(&1.path)) 

      # # Check which image is marked as primary in the final update
      # {primary_image, final_other_images} = Bonfire.Files.split_primary_image(final_post.media)
      # assert primary_image.path == "https://example.com/image2.png"
      # assert length(final_other_images) == 2

      # # Verify the other images are now attachments
      # final_other_urls = final_other_images |> Enum.map(&(&1.path)) 
      # # old primary still there as a normal attachment
      # assert "https://example.com/primary.jpg" in final_other_urls
      # # Should keep other images as attachment
      # assert "https://example.com/image3.gif" in final_other_urls
      # assert "https://example.com/image4.gif" in final_other_urls
    end
  end
end
