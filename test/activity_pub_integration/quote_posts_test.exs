defmodule Bonfire.Federate.ActivityPub.QuotePostsTest do
  use Bonfire.Federate.ActivityPub.DataCase
  import Tesla.Mock
  alias Bonfire.Posts
  alias Bonfire.Social.Quotes
  use Mneme
  @remote_instance "https://mocked.local"
  @remote_actor @remote_instance <> "/users/karen"
  # an author on another instance than the one that quotes them
  @quoted_author "https://example.com/users/karen"

  setup do
    mock(fn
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
    end)

    user = fake_user!()

    # Create original post locally first
    original_attrs = %{post_content: %{html_body: "This is my original content"}}

    {:ok, original_post} =
      Posts.publish(current_user: user, post_attrs: original_attrs, boundary: "public")

    # deliberate lazy caller: a freshly-published post hasn't preloaded :peered
    original_url = Bonfire.Common.URIs.canonical_url(original_post, preload_if_needed: true)

    # Create remote actor
    {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
    to = [ActivityPub.Config.public_uri()]

    %{
      user: user,
      original_post: original_post,
      discussion_url: Bonfire.Common.URIs.based_url("/discussion/" <> id(original_post)),
      post_url: Bonfire.Common.URIs.based_url("/post/" <> id(original_post)),
      original_url: original_url,
      actor: actor,
      to: to
    }
  end

  defp create_quote_post(context, quote_object) do
    # Create a full incoming Create activity to trigger the transformer
    create_activity =
      %{
        "type" => "Create",
        "id" => @remote_instance <> "/activities/" <> Needle.UID.generate(),
        "actor" => context.actor.ap_id,
        "to" => context.to,
        "object" => quote_object,
        "published" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
      |> debug("quote post create activity")

    # Use handle_incoming to trigger the transformer
    {:ok, activity} =
      ActivityPub.Federator.Transformer.handle_incoming(create_activity)
      |> debug("processed quote post activity")

    {:ok, quote_post} =
      {:ok, activity.pointer}
      |> repo().maybe_preload([:post_content, :tags, :media])

    quote_post
  end

  # the same, for a post with FEP-044f's `quote` of our user's post, which needs the authorization our user gave
  defp create_authorized_quote_post(context, quote_object) do
    {:ok, quoted_actor} = ActivityPub.Actor.get_cached(pointer: context.user)

    assert {:ok, %{data: %{"id" => authorization}}} =
             ActivityPub.quote_authorization(
               quoted_actor,
               context.original_url,
               quote_object["id"]
             )

    quote_post =
      create_quote_post(context, Map.put(quote_object, "quoteAuthorization", authorization))

    run_queued_checks()

    repo().preload(quote_post, [:tags, :media], force: true)
  end

  defp assert_valid_quote_post(quote_post, original_post) do
    # Verify no media attachments for quote links
    assert quote_post.media == []

    # Verify the quote post was created correctly
    assert quote_post.post_content.html_body =~ "Great post!"

    # Verify quote relationship via tags
    quote_tags = Bonfire.Social.Tags.list_tags_quote(quote_post)
    assert quote_tags != []
    quote_tag = List.first(quote_tags)
    assert quote_tag.id == original_post.id

    assert Bonfire.Social.FeedLoader.feed_contains?(:remote, quote_post)
  end

  # a local post that anyone, here or elsewhere, may quote without asking
  defp publish_open_post(user) do
    assert {:ok, open_post} =
             Posts.publish(
               current_user: user,
               post_attrs: %{post_content: %{html_body: "Anyone may quote this"}},
               boundary: "public",
               to_circles: [{:local, verbs: [:quote]}, {:activity_pub, verbs: [:quote]}]
             )

    open_post
  end

  describe "incoming quote posts with different formats" do
    # the older formats have no way to ask for approval, so with this tag the quoted post is one that needs none
    setup context do
      if context[:anyone_may_quote] do
        open_post = publish_open_post(context.user)

        %{
          original_post: open_post,
          original_url: Bonfire.Common.URIs.canonical_url(open_post, preload_if_needed: true)
        }
      else
        :ok
      end
    end

    test "FEP-044f primary quote field", context do
      quote_object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "type" => "Note",
        "attributedTo" => context.actor.ap_id,
        "to" => context.to,
        "content" =>
          "Great post! <span class=\"quote-inline\"><br/>RE: <a href=\"#{context.original_url}\">#{context.original_url}</a></span>",
        "quote" => context.original_url,
        "published" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      quote_post = create_authorized_quote_post(context, quote_object)
      assert_valid_quote_post(quote_post, context.original_post)
    end

    @tag :anyone_may_quote
    test "ActivityStreams quoteUrl", context do
      quote_object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "type" => "Note",
        "attributedTo" => context.actor.ap_id,
        "to" => context.to,
        "content" =>
          "Great post! <span class=\"quote-inline\"><br/>RE: <a href=\"#{context.original_url}\">#{context.original_url}</a></span>",
        "quoteUrl" => context.original_url,
        "published" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      quote_post = create_quote_post(context, quote_object)
      assert_valid_quote_post(quote_post, context.original_post)
    end

    @tag :anyone_may_quote
    test "Fedibird quoteUri", context do
      quote_object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "type" => "Note",
        "attributedTo" => context.actor.ap_id,
        "to" => context.to,
        "content" =>
          "Great post! <span class=\"quote-inline\"><br/>RE: <a href=\"#{context.original_url}\">#{context.original_url}</a></span>",
        "quoteUri" => context.original_url,
        "published" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      quote_post = create_quote_post(context, quote_object)
      assert_valid_quote_post(quote_post, context.original_post)
    end

    @tag :anyone_may_quote
    test "Misskey _misskey_quote", context do
      quote_object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "type" => "Note",
        "attributedTo" => context.actor.ap_id,
        "to" => context.to,
        "content" =>
          "Great post! <span class=\"quote-inline\"><br/>RE: <a href=\"#{context.original_url}\">#{context.original_url}</a></span>",
        "_misskey_quote" => context.original_url,
        "published" => DateTime.utc_now() |> DateTime.to_iso8601()
      }

      quote_post = create_quote_post(context, quote_object)
      assert_valid_quote_post(quote_post, context.original_post)
    end

    @tag :anyone_may_quote
    test "FEP-e232 Link tag with Misskey rel", context do
      quote_object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "type" => "Note",
        "attributedTo" => context.actor.ap_id,
        "to" => context.to,
        "content" =>
          "Great post! <span class=\"quote-inline\"><br/>RE: <a href=\"#{context.original_url}\">#{context.original_url}</a></span>",
        "published" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "tag" => [
          %{
            "type" => "Link",
            "mediaType" =>
              "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\"",
            "rel" => "https://misskey-hub.net/ns#_misskey_quote",
            "href" => context.original_url
          }
        ]
      }

      quote_post = create_quote_post(context, quote_object)
      assert_valid_quote_post(quote_post, context.original_post)
    end

    test "transformer replaces a Bridgy Fed ld+json Link (no rel) next to a `quoteUrl` with a single canonical quote tag",
         context do
      # Regression for bonfire-app#1759: next to `quoteUrl`, Bridgy Fed sends a `tag` Link carrying an ld+json mediaType and a `name` of `"RE: <url>"`, but no `rel`. Kept beside the quote tag, it would be rendered as a broken duplicate link preview.
      bridgy_note = %{
        "type" => "Note",
        "quoteUrl" => context.original_url,
        "tag" => [
          %{
            "type" => "Link",
            "mediaType" =>
              "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\"",
            "name" =>
              "RE: https://bsky.app/profile/did:plc:xgvzy7ni6ig6ievcbls5jaxe/post/3mnpqevv37c2w",
            "href" => context.original_url
          }
        ]
      }

      fixed = ActivityPub.Federator.Transformer.fix_quote(bridgy_note)

      quote_links =
        fixed["tag"]
        |> List.wrap()
        |> Enum.filter(fn
          %{"type" => "Link", "href" => href} -> href == context.original_url
          _ -> false
        end)

      # exactly one quote Link remains, carrying a recognised quote rel (no bare duplicate)
      assert [%{"rel" => rel}] = quote_links

      assert rel in [
               "https://misskey-hub.net/ns#_misskey_quote",
               "https://w3id.org/fep/044f#quote"
             ]
    end

    @tag :anyone_may_quote
    test "Bridgy Fed quote (ld+json Link tag without rel) does not create a duplicate link preview",
         context do
      # Full incoming shape as captured from bsky.brid.gy: quoteUrl + _misskey_quote + a bare
      # `Link` tag (no rel). Must yield exactly one quote and NO link-preview media.
      quote_object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "type" => "Note",
        "attributedTo" => context.actor.ap_id,
        "to" => context.to,
        "content" =>
          "Great post! <span class=\"quote-inline\"><br/>RE: <a href=\"#{context.original_url}\">#{context.original_url}</a></span>",
        "quoteUrl" => context.original_url,
        "_misskey_quote" => context.original_url,
        "published" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "tag" => [
          %{
            "type" => "Link",
            "mediaType" =>
              "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\"",
            "name" =>
              "RE: https://bsky.app/profile/did:plc:xgvzy7ni6ig6ievcbls5jaxe/post/3mnpqevv37c2w",
            "href" => context.original_url
          }
        ]
      }

      quote_post = create_quote_post(context, quote_object)
      assert_valid_quote_post(quote_post, context.original_post)
    end

    test "full compatibility format with multiple fields", context do
      quote_object = %{
        "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
        "type" => "Note",
        "attributedTo" => context.actor.ap_id,
        "to" => context.to,
        "content" =>
          "Great post! <span class=\"quote-inline\"><br/>RE: <a href=\"#{context.original_url}\">#{context.original_url}</a></span>",
        "quote" => context.original_url,
        "quoteUrl" => context.original_url,
        "quoteUri" => context.original_url,
        "_misskey_quote" => context.original_url,
        "published" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "tag" => [
          %{
            "type" => "Link",
            "mediaType" =>
              "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\"",
            "rel" => "https://misskey-hub.net/ns#_misskey_quote",
            "href" => context.original_url
          }
        ]
      }

      quote_post = create_authorized_quote_post(context, quote_object)
      assert_valid_quote_post(quote_post, context.original_post)
    end
  end

  test "handles quote posts with mixed quote and regular link tags", context do
    quote_object = %{
      "id" => @remote_instance <> "/pub/" <> Needle.UID.generate(),
      "type" => "Note",
      "attributedTo" => context.actor.ap_id,
      "to" => context.to,
      "content" => "Great post! Also check this out: https://example.com/regular-link",
      "quote" => context.original_url,
      "published" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "tag" => [
        # Quote link
        %{
          "type" => "Link",
          "mediaType" => "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\"",
          "rel" => "https://misskey-hub.net/ns#_misskey_quote",
          "href" => context.original_url
        },
        # Regular link  
        %{
          "type" => "Link",
          "mediaType" => "text/html",
          "href" => "https://example.com/regular-link",
          "name" => "Example Link"
        }
      ]
    }

    quote_post = create_authorized_quote_post(context, quote_object)

    # Should have regular link in attachments/media (but not quote link)
    assert [_] = quote_post.media

    # Should have quote relationship
    quote_tags = Bonfire.Social.Tags.list_tags_quote(quote_post)
    assert [_] = quote_tags
    assert List.first(quote_tags).id == context.original_post.id
  end

  test "directly creates valid local quote post when boundaries allow", context do
    # Create a local quote post
    quote_attrs = %{
      post_content: %{
        html_body: "Great post! #{context.original_url}"
      }
    }

    {:ok, quote_post} =
      Posts.publish(
        current_user: context.user,
        post_attrs: quote_attrs,
        boundary: "public"
      )
      |> repo().maybe_preload([:post_content, :tags, :media])

    # Verify the quote post was created correctly
    assert quote_post.post_content.html_body =~ "Great post!"

    assert [] = quote_post.media

    # Verify quote relationship via tags
    quote_tags = Bonfire.Social.Tags.list_tags_quote(quote_post)
    assert quote_tags != []
    quote_tag = List.first(quote_tags)
    assert quote_tag.id == context.original_post.id

    assert Bonfire.Social.FeedLoader.feed_contains?(:local, quote_post)

    ## Check ActivityPub representation to verify quote handling

    # Fetch the ActivityPub JSON representation
    {:ok, %{data: ap_json}} =
      ActivityPub.Object.get_cached(pointer: quote_post)
      |> debug("ActivityPub object for local quote post")

    # Verify the quote field is present
    assert ap_json["quote"] == context.original_url

    # When user quotes their own post no authorization stamp is required, but we currently add one anyway
    assert ap_json["quoteAuthorization"]

    # Verify FEP-e232 Link tag compatibility
    link_tags =
      (ap_json["tag"] || [])
      |> Enum.filter(fn tag ->
        is_map(tag) and
          tag["type"] == "Link" and
          tag["rel"] == "https://misskey-hub.net/ns#_misskey_quote" and
          tag["href"] == context.original_url
      end)

    assert length(link_tags) > 0
  end

  test "creates quote post with post URL format", context do
    # Create a local quote post using the post URL format
    quote_attrs = %{
      post_content: %{
        html_body: "Great post! #{context.post_url}"
      }
    }

    {:ok, quote_post} =
      Posts.publish(
        current_user: context.user,
        post_attrs: quote_attrs,
        boundary: "public"
      )
      |> repo().maybe_preload([:post_content, :tags, :media])

    # Verify the quote post was created correctly
    assert quote_post.post_content.html_body =~ "Great post!"
    assert [] = quote_post.media

    # Verify quote relationship via tags
    quote_tags = Bonfire.Social.Tags.list_tags_quote(quote_post)
    assert quote_tags != []
    quote_tag = List.first(quote_tags)
    assert quote_tag.id == context.original_post.id
  end

  test "creates quote post with discussion URL format", context do
    # Create a local quote post using the discussion URL format
    quote_attrs = %{
      post_content: %{
        html_body: "Great discussion! #{context.discussion_url}"
      }
    }

    {:ok, quote_post} =
      Posts.publish(
        current_user: context.user,
        post_attrs: quote_attrs,
        boundary: "public"
      )
      |> repo().maybe_preload([:post_content, :tags, :media])

    # Verify the quote post was created correctly
    assert quote_post.post_content.html_body =~ "Great discussion!"
    assert [] = quote_post.media

    # Verify quote relationship via tags
    quote_tags = Bonfire.Social.Tags.list_tags_quote(quote_post)
    assert quote_tags != []
    quote_tag = List.first(quote_tags)
    assert quote_tag.id == context.original_post.id
  end

  test "makes a request to quote a local post when boundaries don't directly allow quoting (but allow requesting)",
       context do
    # Create a local quote post
    quote_attrs = %{
      post_content: %{
        html_body: "Great post! #{context.original_url}"
      }
    }

    other_user = fake_user!()

    {:ok, quote_post} =
      Posts.publish(
        current_user: other_user,
        post_attrs: quote_attrs,
        boundary: "public"
      )
      |> repo().maybe_preload([:post_content, :tags, :media])

    # Verify the post was created correctly
    assert quote_post.post_content.html_body =~ "Great post!"

    assert [] = quote_post.media

    # Verify that quote is pending and has not been inserted via tags
    quote_tags = Bonfire.Social.Tags.list_tags_quote(quote_post)
    assert quote_tags == []

    # verify a Request was created to quote the original post
    assert Quotes.requested?(id(quote_post), context.original_post)
    assert {:ok, _request} = Quotes.requested(quote_post, context.original_post)

    # Verify the request appears in the quoted post creator's notifications
    assert Bonfire.Social.FeedLoader.feed_contains?(:notifications, "This is my original content",
             current_user: context.user
           )

    # Bonfire.Boundaries.Debug.debug_object_acls(context.original_post)

    ## Check ActivityPub representation: it says what it quotes, which the quoted author's server needs to approve it, but not that this is approved

    # Fetch the ActivityPub JSON representation
    {:ok, %{data: ap_json}} =
      ActivityPub.Object.get_cached(pointer: quote_post)
      |> debug("ActivityPub object for local quote post")

    assert ap_json["quote"] == context.original_url
    refute ap_json["quoteAuthorization"]

    # no FEP-e232 Link tag yet, as servers that don't know about approvals would show the quote
    link_tags =
      (ap_json["tag"] || [])
      |> Enum.filter(fn tag ->
        is_map(tag) and
          tag["type"] == "Link" and
          tag["rel"] == "https://misskey-hub.net/ns#_misskey_quote" and
          tag["href"] == context.original_url
      end)

    refute length(link_tags) > 0

    assert ap_json["interactionPolicy"]["canQuote"]["automaticApproval"]
  end

  test "accepting a quote request adds quoteAuthorization to the AP JSON", context do
    other_user = fake_user!()

    # other_user creates a quote of user's post (creates a request since no direct permission)
    quote_attrs = %{
      post_content: %{html_body: "Quoting this! #{context.original_url}"}
    }

    {:ok, quote_post} =
      Posts.publish(
        current_user: other_user,
        post_attrs: quote_attrs,
        boundary: "public"
      )

    # Verify request was created
    assert {:ok, _request} = Quotes.requested(quote_post, context.original_post)

    # Before acceptance: ap_quote_fields should not return quoteAuthorization
    {:ok, actor} = ActivityPub.Actor.get_cached(pointer: other_user.id)
    {pre_fields, _} = Quotes.ap_quote_fields(actor, quote_post)
    refute pre_fields["quoteAuthorization"]

    # Accept the quote request
    {:ok, _} = Quotes.accept_quote(quote_post, context.original_post)

    # After acceptance: ap_quote_fields should include quoteAuthorization
    # (for local users, the QuoteAuthorization is created on-demand by ap_quote_fields
    # since the quoted object is local; for federated case, it's stored from Accept's result)
    {post_fields, post_tags} = Quotes.ap_quote_fields(actor, quote_post)

    assert post_fields["quoteAuthorization"],
           "quoteAuthorization should be available after acceptance"

    assert post_fields["quote"] == context.original_url
    assert length(post_tags) > 0
  end

  # `automaticApproval` means the quoted author's server answers a QuoteRequest at once, not that none is needed: without its Accept there is no authorization to show, and Mastodon keeps the quote "Pending"
  describe "a local user quoting a remote post" do
    test "that approves quotes automatically asks for approval, and has the quote once it is accepted",
         context do
      {quoted_url, quoted_post} =
        receive_quotable_note(context, %{
          "automaticApproval" => [ActivityPub.Config.public_uri()]
        })

      quote_post = publish_quote("Quoting this!", quotes: [quoted_post])

      assert [quote_request] = queued_activities("QuoteRequest")
      assert quote_request["object"] == quoted_url
      assert @remote_actor in List.wrap(quote_request["to"])

      # Mastodon makes its copy of our post from the one in the request, and drops the request without an answer when that doesn't say what it quotes
      assert quote_request["instrument"]["quote"] == quoted_url

      assert Bonfire.Social.Tags.list_tags_quote(quote_post) == [],
             "not quoted before the author's server has answered"

      authorization_url = "#{quoted_url}/quote_authorizations/1"

      assert {:ok, _} =
               ActivityPub.Federator.Transformer.handle_incoming(%{
                 "id" => "#{quoted_url}/accepts/1",
                 "type" => "Accept",
                 "actor" => @remote_actor,
                 "to" => [quote_request["actor"]],
                 "object" => quote_request["id"],
                 "result" => authorization_url
               })

      assert [quoted] = Bonfire.Social.Tags.list_tags_quote(quote_post)
      assert quoted.id == id(quoted_post)

      assert {:ok, %{data: ap_json}} = ActivityPub.Object.get_cached(pointer: id(quote_post))
      assert ap_json["quote"] == quoted_url
      assert ap_json["quoteAuthorization"] == authorization_url
    end

    test "no longer says it is a quote once the author declines, and tells who has the post",
         context do
      {quoted_url, quoted_post} = receive_quotable_note(context, manual_approval())
      quote_post = publish_quote("Quoting this!", quotes: [quoted_post])

      assert [quote_request] = queued_activities("QuoteRequest")
      assert {:ok, %{data: pending_json}} = ActivityPub.Object.get_cached(pointer: id(quote_post))
      assert pending_json["quote"] == quoted_url, "control: sent out as a quote"

      assert {:ok, _} =
               ActivityPub.Federator.Transformer.handle_incoming(%{
                 "id" => "#{quoted_url}/rejects/1",
                 "type" => "Reject",
                 "actor" => @remote_actor,
                 "to" => [quote_request["actor"]],
                 "object" => quote_request["id"]
               })

      assert {:ok, %{data: ap_json}} = ActivityPub.Object.get_cached(pointer: id(quote_post))
      refute ap_json["quote"]

      assert [update] = queued_activities("Update")
      assert update["actor"] == quote_request["actor"]
    end

    # that server got the post in our QuoteRequest, and nobody there has to follow our user or be addressed in the post
    test "tells the quoted author's server about edits and the deletion of the post, also once it is no longer a quote",
         context do
      {quoted_url, quoted_post} = receive_open_note(context)
      quoter = fake_user!()

      assert {:ok, quote_post} =
               Posts.publish(
                 current_user: quoter,
                 post_attrs: %{post_content: %{html_body: "Quoting this!"}},
                 boundary: "public",
                 quotes: [quoted_post]
               )

      assert {:ok, _} =
               Bonfire.Social.PostContents.edit(quoter, id(quote_post), %{
                 html_body: "Quoting this, edited"
               })

      assert [update] = queued_activities("Update")
      assert @quoted_author in hidden_recipients(update)

      assert [quote_request] = queued_activities("QuoteRequest")
      authorization_url = "#{quoted_url}/quote_authorizations/1"

      assert {:ok, _} =
               ActivityPub.Federator.Transformer.handle_incoming(%{
                 "id" => "#{quoted_url}/accepts/1",
                 "type" => "Accept",
                 "actor" => @quoted_author,
                 "to" => [quote_request["actor"]],
                 "object" => quote_request["id"],
                 "result" => authorization_url
               })

      assert quoted_ids(quote_post) == [id(quoted_post)], "control: accepted"
      revoke(context, authorization_url)
      assert quoted_ids(quote_post) == [], "control: revoked"

      assert {:ok, _} = Bonfire.Social.Objects.delete(quote_post, current_user: quoter)

      assert [delete] = queued_activities("Delete")
      assert delete["object"] == quote_request["instrument"]["id"]
      assert @quoted_author in hidden_recipients(delete)
    end

    test "loses the quote when the author revokes the approval", context do
      {quoted_url, quoted_post} = receive_open_note(context)
      quote_post = publish_quote("Quoting this!", quotes: [quoted_post])

      assert [quote_request] = queued_activities("QuoteRequest")
      authorization_url = "#{quoted_url}/quote_authorizations/1"

      assert {:ok, _} =
               ActivityPub.Federator.Transformer.handle_incoming(%{
                 "id" => "#{quoted_url}/accepts/1",
                 "type" => "Accept",
                 "actor" => @quoted_author,
                 "to" => [quote_request["actor"]],
                 "object" => quote_request["id"],
                 "result" => authorization_url
               })

      assert quoted_ids(quote_post) == [id(quoted_post)], "control: accepted"

      revoke(context, authorization_url)

      assert quoted_ids(quote_post) == []
      assert {:ok, %{data: ap_json}} = ActivityPub.Object.get_cached(pointer: id(quote_post))
      refute ap_json["quote"]
      refute ap_json["quoteAuthorization"]
    end

    test "that approves quotes manually asks for approval", context do
      {quoted_url, quoted_post} = receive_quotable_note(context, manual_approval())
      quote_post = publish_quote("Quoting this!", quotes: [quoted_post])

      assert [%{"object" => ^quoted_url}] = queued_activities("QuoteRequest")
      assert Bonfire.Social.Tags.list_tags_quote(quote_post) == []
    end

    test "that states no quote policy asks for approval", context do
      {quoted_url, quoted_post} = receive_quotable_note(context, nil)
      quote_post = publish_quote("Quoting this!", quotes: [quoted_post])

      assert [%{"object" => ^quoted_url}] = queued_activities("QuoteRequest")
      assert Bonfire.Social.Tags.list_tags_quote(quote_post) == []
    end

    # the composer sends the quoted post as its URL in the body too. On `example.com`, as only a real top-level domain is detected as a link in the text
    test "by its URL in the text asks for approval", context do
      author = "https://example.com/users/karen"

      {quoted_url, _quoted_post} =
        receive_quotable_note(context, manual_approval(author), author)

      quote_post = publish_quote("Quoting this! #{quoted_url}")

      assert [%{"object" => ^quoted_url}] = queued_activities("QuoteRequest")
      assert Bonfire.Social.Tags.list_tags_quote(quote_post) == []
    end

    # the first contact with a server takes several requests, as it checks our signature by fetching our actor before it answers
    test "by the URL of a post not seen here before asks for approval, also when its server is slow",
         context do
      quick_url = serve_unseen_note(context, 0)
      publish_quote("Quoting this! #{quick_url}")

      assert [%{"object" => ^quick_url}] = queued_activities("QuoteRequest"),
             "control: a post we have to fetch first can be quoted"

      slow_url = serve_unseen_note(context, 5_000)
      publish_quote("Quoting this too! #{slow_url}")

      assert slow_url in Enum.map(queued_activities("QuoteRequest"), & &1["object"])
    end
  end

  defp hidden_recipients(activity), do: List.wrap(activity["bcc"])

  # a public note on example.com that is only known to its server, which takes `delay` ms to answer
  defp serve_unseen_note(context, delay) do
    url = "#{@quoted_author}/statuses/#{System.unique_integer([:positive])}"

    mock(fn
      %{method: :get, url: ^url} ->
        Process.sleep(delay)

        json(%{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => url,
          "type" => "Note",
          "attributedTo" => @quoted_author,
          "to" => context.to,
          "content" => "Quote me",
          "interactionPolicy" => %{"canQuote" => manual_approval(@quoted_author)},
          "published" => DateTime.utc_now() |> DateTime.to_iso8601()
        })

      %{method: :get, url: @quoted_author} ->
        json(Simulate.actor_json(@quoted_author, "karen"))

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    url
  end

  # Karen (on mocked.local) quotes posts by an author on example.com
  describe "an incoming quote of someone else's post" do
    test "that needs approval and has no authorization is a link, not a quote", context do
      {quoted_url, _} =
        receive_quotable_note(context, manual_approval(@quoted_author), @quoted_author)

      quote_post =
        receive_quote(context, %{
          "quote" => quoted_url,
          "content" => ~s(<p>Look</p><p>RE: <a href="#{quoted_url}">#{quoted_url}</a></p>)
        })

      run_queued_checks()

      assert quoted_ids(quote_post) == []
      assert links_to(quote_post, quoted_url) == 1
    end

    test "that is refused still links to it when the text doesn't", context do
      {quoted_url, _} =
        receive_quotable_note(context, manual_approval(@quoted_author), @quoted_author)

      quote_post =
        receive_quote(context, %{"quote" => quoted_url, "content" => "<p>Look</p>"})

      run_queued_checks()

      assert quoted_ids(quote_post) == []
      assert links_to(quote_post, quoted_url) == 1
    end

    # Mastodon's own link in the text is to the post's web page, not its AP id
    test "that is refused is linked to once when the text links to its web page", context do
      {quoted_url, _} =
        receive_quotable_note(context, manual_approval(@quoted_author), @quoted_author)

      web_url = "https://example.com/@karen/#{Path.basename(quoted_url)}"

      {:ok, %{data: data} = ap_object} = ActivityPub.Object.get_cached(ap_id: quoted_url)

      {:ok, _} =
        ActivityPub.Object.do_update_existing(ap_object, %{data: Map.put(data, "url", web_url)})

      quote_post =
        receive_quote(context, %{
          "quote" => quoted_url,
          "content" => ~s(<p>Look <a href="#{web_url}">here</a></p>)
        })

      assert quoted_ids(quote_post) == []
      assert links_to(quote_post, web_url) == 1
      assert links_to(quote_post, quoted_url) == 0
    end

    test "with a valid authorization becomes a quote once that was checked", context do
      {quoted_url, quoted_post} =
        receive_quotable_note(context, manual_approval(@quoted_author), @quoted_author)

      note_id = new_note_id()
      authorization = authorization(quoted_url, note_id)
      serve_authorization(authorization)

      quote_post =
        receive_quote(context, %{
          "id" => note_id,
          "quote" => quoted_url,
          "quoteAuthorization" => authorization["id"]
        })

      assert quoted_ids(quote_post) == [], "not quoted before the authorization was checked"

      run_queued_checks()
      assert quoted_ids(quote_post) == [id(quoted_post)]
    end

    test "with an authorization given for another post is not a quote, and nothing is sent",
         context do
      {quoted_url, _} =
        receive_quotable_note(context, manual_approval(@quoted_author), @quoted_author)

      authorization = authorization(quoted_url, new_note_id())
      serve_authorization(authorization)

      quote_post =
        receive_quote(context, %{
          "quote" => quoted_url,
          "quoteAuthorization" => authorization["id"]
        })

      run_queued_checks()

      assert quoted_ids(quote_post) == []
      assert links_to(quote_post, quoted_url) == 1
      assert queued_activities("Reject") == []
      assert queued_activities("Delete") == []
    end

    test "with an authorization that doesn't check out leaves the request for our user to answer",
         context do
      %{quote_post_id: quote_post_id} =
        receive_quote_request(context, %{
          "quoteAuthorization" => "#{@remote_actor}/quote_authorizations/missing"
        })

      run_queued_checks()

      assert quoted_ids(quote_post_id) == []
      assert Quotes.requested?(quote_post_id, context.original_post)
      assert queued_activities("Reject") == []
    end

    test "becomes a quote when an Update brings the authorization", context do
      {quoted_url, quoted_post} =
        receive_quotable_note(context, manual_approval(@quoted_author), @quoted_author)

      note = quote_note(context, %{"quote" => quoted_url})
      quote_post = create_quote_post(context, note)

      run_queued_checks()
      assert quoted_ids(quote_post) == [], "control: not quoted without an authorization"

      authorization = authorization(quoted_url, note["id"])
      serve_authorization(authorization)

      authorized_note = Map.put(note, "quoteAuthorization", authorization["id"])
      receive_update(context, authorized_note)

      run_queued_checks()
      assert quoted_ids(quote_post) == [id(quoted_post)]

      receive_update(context, Map.put(authorized_note, "content", "<p>Look, edited</p>"))

      assert quoted_ids(quote_post) == [id(quoted_post)],
             "an edit keeps the quote while its authorization is checked again"

      receive_update(context, Map.put(note, "content", "<p>Look, edited again</p>"))

      assert quoted_ids(quote_post) == [],
             "an edit without the authorization is of an unapproved quote"

      assert links_to(quote_post, quoted_url) == 1
    end

    # FEP-044f: upon a `Delete` of the authorization, third parties MUST consider the quote unapproved
    test "is no longer a quote once its authorization is revoked", context do
      {quoted_url, quoted_post} =
        receive_quotable_note(context, manual_approval(@quoted_author), @quoted_author)

      note_id = new_note_id()
      %{"id" => authorization_url} = authorization = authorization(quoted_url, note_id)
      serve_authorization(authorization)

      quote_post =
        receive_quote(context, %{
          "id" => note_id,
          "quote" => quoted_url,
          "quoteAuthorization" => authorization_url
        })

      run_queued_checks()
      assert quoted_ids(quote_post) == [id(quoted_post)], "control: authorized"

      revoke(context, authorization_url)
      assert quoted_ids(quote_post) == []
    end

    test "that anyone may quote is not a quote with an authorization that isn't valid", context do
      {quoted_url, quoted_post} = receive_open_note(context)

      quote_post =
        receive_quote(context, %{
          "quote" => quoted_url,
          "quoteAuthorization" => "#{@quoted_author}/quote_authorizations/missing"
        })

      assert quoted_ids(quote_post) == [id(quoted_post)], "control: the policy allows it"

      run_queued_checks()
      assert quoted_ids(quote_post) == []
    end

    test "that anyone may quote doesn't come back with an edit once it was revoked", context do
      {quoted_url, quoted_post} = receive_open_note(context)

      note = quote_note(context, %{"quote" => quoted_url})
      %{"id" => authorization_url} = authorization = authorization(quoted_url, note["id"])
      serve_authorization(authorization)

      quote_post =
        create_quote_post(context, Map.put(note, "quoteAuthorization", authorization_url))

      run_queued_checks()
      assert quoted_ids(quote_post) == [id(quoted_post)], "control: authorized"

      receive_update(context, Map.put(note, "content", "<p>Look, edited</p>"))

      assert quoted_ids(quote_post) == [id(quoted_post)],
             "control: an edit keeps a quote that the policy allows"

      revoke(context, authorization_url)
      assert quoted_ids(quote_post) == []

      receive_update(context, Map.put(note, "content", "<p>Look, edited again</p>"))
      run_queued_checks()
      assert quoted_ids(quote_post) == []
    end

    test "that anyone may quote is a quote without an authorization", context do
      {quoted_url, quoted_post} = receive_open_note(context)

      quote_post = receive_quote(context, %{"quote" => quoted_url})
      assert quoted_ids(quote_post) == [id(quoted_post)]
    end

    # an older server can't ask, but that doesn't give it the author's consent
    test "that needs approval is a link when it comes from an older server too", context do
      {quoted_url, _} =
        receive_quotable_note(context, manual_approval(@quoted_author), @quoted_author)

      remote_quote = receive_quote(context, %{"quoteUrl" => quoted_url})
      assert quoted_ids(remote_quote) == []
      assert links_to(remote_quote, quoted_url) == 1

      quote_of_ours = receive_quote(context, %{"quoteUrl" => context.original_url})
      assert quoted_ids(quote_of_ours) == []
      assert links_to(quote_of_ours, context.original_url) == 1
    end

    test "that only its author may quote is a link", context do
      {quoted_url, _} =
        receive_quotable_note(
          context,
          %{"automaticApproval" => [@quoted_author]},
          @quoted_author
        )

      quote_post = receive_quote(context, %{"quoteUrl" => quoted_url})
      assert quoted_ids(quote_post) == []
      assert links_to(quote_post, quoted_url) == 1
    end

    # as from software that doesn't know about quotes, eg. PeerTube
    test "that states no quote policy is a quote, whichever field it came in", context do
      {quoted_url, quoted_post} = receive_quotable_note(context, nil, @quoted_author)

      assert receive_quote(context, %{"quote" => quoted_url}) |> quoted_ids() == [id(quoted_post)]

      assert receive_quote(context, %{"quoteUrl" => quoted_url}) |> quoted_ids() == [
               id(quoted_post)
             ]
    end

    test "can also be of the author's own post, without an authorization", context do
      {quoted_url, quoted_post} = receive_quotable_note(context, manual_approval())

      quote_post = receive_quote(context, %{"quote" => quoted_url})
      assert quoted_ids(quote_post) == [id(quoted_post)]
    end
  end

  # a link is a quote when the policy of what it links to allows it, or there is none
  describe "an incoming post that only links to" do
    test "a local post anyone may quote is a quote of it", context do
      open_post = publish_open_post(context.user)
      url = Bonfire.Common.URIs.canonical_url(open_post, preload_if_needed: true)

      quote_post =
        receive_quote(context, %{"content" => ~s(<p>See <a href="#{url}">this</a></p>)})

      assert quoted_ids(quote_post) == [id(open_post)]
    end

    test "a remote post anyone may quote is a quote of it", context do
      {url, linked_post} = receive_open_note(context)

      quote_post =
        receive_quote(context, %{"content" => ~s(<p>See <a href="#{url}">this</a></p>)})

      assert quoted_ids(quote_post) == [id(linked_post)]
      assert queued_activities("QuoteRequest") == []
    end

    test "a post that needs approval stays a link, and nobody is asked", context do
      {url, _} =
        receive_quotable_note(context, manual_approval(@quoted_author), @quoted_author)

      remote_link =
        receive_quote(context, %{"content" => ~s(<p>See <a href="#{url}">this</a></p>)})

      assert quoted_ids(remote_link) == []
      assert links_to(remote_link, url) == 1

      local_link =
        receive_quote(context, %{
          "content" => ~s(<p>See <a href="#{context.original_url}">this</a></p>)
        })

      assert quoted_ids(local_link) == []
      refute Quotes.requested?(id(local_link), context.original_post)
      assert queued_activities("QuoteRequest") == []
    end

    # FEP-e232: a `tag` that links to an AP object, without a `rel` that says it is a quote
    test "a post in a tag that doesn't say it is a quote follows its policy", context do
      {closed_url, _} =
        receive_quotable_note(context, manual_approval(@quoted_author), @quoted_author)

      closed_link =
        receive_quote(context, %{"tag" => [object_link(closed_url, "RE: #{closed_url}")]})

      assert quoted_ids(closed_link) == []
      assert links_to(closed_link, closed_url) == 1

      {open_url, open_post} = receive_open_note(context)

      open_link = receive_quote(context, %{"tag" => [object_link(open_url, "Something")]})
      assert quoted_ids(open_link) == [id(open_post)]
    end

    # as from software that doesn't know about quotes
    test "a post that states no quote policy is a quote of it", context do
      {url, linked_post} = receive_quotable_note(context, nil, @quoted_author)

      quote_post =
        receive_quote(context, %{"content" => ~s(<p>See <a href="#{url}">this</a></p>)})

      assert quoted_ids(quote_post) == [id(linked_post)]
    end

    # a profile has no quote policy either, but is no post to quote
    test "someone's profile stays a link", context do
      # so that we know of them
      receive_open_note(context)

      quote_post =
        receive_quote(context, %{
          "content" => ~s(<p>See <a href="#{@quoted_author}">them</a></p>)
        })

      assert quoted_ids(quote_post) == []
      assert links_to(quote_post, @quoted_author) == 1
    end

    test "a post anyone may quote, next to a declared quote, is only a link", context do
      {quoted_url, _} = receive_quotable_note(context, manual_approval())
      {url, _} = receive_open_note(context)

      quote_post =
        receive_quote(context, %{
          "quote" => quoted_url,
          "content" => ~s(<p>See <a href="#{url}">this</a></p>)
        })

      assert [quoted_id] = quoted_ids(quote_post)
      assert {:ok, %{pointer_id: ^quoted_id}} = ActivityPub.Object.get_cached(ap_id: quoted_url)
      assert links_to(quote_post, url) == 1
    end
  end

  defp object_link(url, name) do
    %{
      "type" => "Link",
      "mediaType" => "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\"",
      "name" => name,
      "href" => url
    }
  end

  # by an author on example.com, whose policy lets anyone quote it
  defp receive_open_note(context) do
    receive_quotable_note(
      context,
      %{"automaticApproval" => [ActivityPub.Config.public_uri()]},
      @quoted_author
    )
  end

  # the quoted author on example.com deletes the authorization they gave
  defp revoke(context, authorization_url) do
    serve_authorization(%{
      "id" => authorization_url,
      "type" => "Tombstone",
      "formerType" => "QuoteAuthorization"
    })

    ActivityPub.Federator.Transformer.handle_incoming(%{
      "id" => authorization_url <> "#delete",
      "type" => "Delete",
      "actor" => @quoted_author,
      "to" => context.to,
      "object" => authorization_url
    })
    |> debug("revoked")
  end

  defp new_note_id, do: "#{@remote_actor}/statuses/#{System.unique_integer([:positive])}"

  # a public note by Karen on mocked.local, with `fields` on top
  defp quote_note(context, fields) do
    Map.merge(
      %{
        "id" => new_note_id(),
        "type" => "Note",
        "attributedTo" => context.actor.ap_id,
        "to" => context.to,
        "content" => "<p>Look</p>",
        "published" => DateTime.utc_now() |> DateTime.to_iso8601()
      },
      fields
    )
  end

  defp receive_quote(context, fields), do: create_quote_post(context, quote_note(context, fields))

  # with a `tag` list even when it's empty, as Mastodon sends
  defp receive_update(context, note) do
    note = Map.put_new(note, "tag", [])

    assert {:ok, _} =
             ActivityPub.Federator.Transformer.handle_incoming(%{
               "type" => "Update",
               "id" => "#{note["id"]}#updates/#{System.unique_integer([:positive])}",
               "actor" => context.actor.ap_id,
               "to" => context.to,
               "object" =>
                 Map.put(
                   note,
                   "updated",
                   DateTime.utc_now() |> DateTime.add(60) |> DateTime.to_iso8601()
                 )
             })
  end

  # what the quoted author's server serves as its consent to `note_id` quoting `quoted_url`
  defp authorization(quoted_url, note_id) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{@quoted_author}/quote_authorizations/#{System.unique_integer([:positive])}",
      "type" => "QuoteAuthorization",
      "attributedTo" => @quoted_author,
      "interactingObject" => note_id,
      "interactionTarget" => quoted_url
    }
  end

  defp serve_authorization(%{"id" => url} = authorization) do
    mock(fn
      %{method: :get, url: ^url} -> json(authorization)
      %{method: :get, url: @quoted_author} -> json(Simulate.actor_json(@quoted_author, "karen"))
      %{method: :get, url: @remote_actor} -> json(Simulate.actor_json(@remote_actor))
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)
  end

  # authorizations are checked in the background, as that fetches them from the quoted author's server
  defp run_queued_checks, do: Oban.drain_queue(queue: :remote_fetcher)

  # read again, as the tags already loaded on a post can be from before a check
  defp quoted_ids(post) do
    assert {:ok, post} = Posts.read(id(post), skip_boundary_check: true)

    post
    |> repo().preload(:tags, force: true)
    |> Bonfire.Social.Tags.list_tags_quote()
    |> Enum.map(&id/1)
  end

  # how many links to `url` the stored text has
  defp links_to(post, url) do
    assert {:ok, %{post_content: %{html_body: html}}} =
             Posts.read(id(post), skip_boundary_check: true)

    html |> Floki.parse_fragment!() |> Floki.find(~s(a[href="#{url}"])) |> length()
  end

  defp manual_approval(author \\ @remote_actor) do
    %{
      "automaticApproval" => [author],
      "manualApproval" => [ActivityPub.Config.public_uri()]
    }
  end

  # an incoming public note by the remote `author`, with `can_quote` as its quote policy (none when nil), which its server also serves. Returns its URL and our copy of it
  defp receive_quotable_note(context, can_quote, author \\ @remote_actor) do
    url = "#{author}/statuses/#{System.unique_integer([:positive])}"

    note =
      %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => url,
        "type" => "Note",
        "attributedTo" => author,
        "to" => context.to,
        "content" => "Quote me",
        "published" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
      |> then(
        &if(can_quote,
          do: Map.put(&1, "interactionPolicy", %{"canQuote" => can_quote}),
          else: &1
        )
      )

    mock(fn
      %{method: :get, url: ^url} -> json(note)
      %{method: :get, url: ^author} -> json(Simulate.actor_json(author, "karen"))
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)

    assert {:ok, %{pointer: %{id: pointer_id}}} =
             ActivityPub.Federator.Transformer.handle_incoming(%{
               "type" => "Create",
               "id" => url <> "/activity",
               "actor" => author,
               "to" => context.to,
               "object" => note
             })

    assert {:ok, post} = Posts.read(pointer_id, skip_boundary_check: true)
    {url, repo().maybe_preload(post, :peered)}
  end

  defp publish_quote(text, opts \\ []) do
    assert {:ok, quote_post} =
             Posts.publish(
               [
                 current_user: fake_user!(),
                 post_attrs: %{post_content: %{html_body: text}},
                 boundary: "public"
               ] ++ opts
             )

    quote_post
  end

  # Mastodon keeps a quote "Pending" until the quoted author's server sends an Accept whose `object` is the QuoteRequest it sent, addressed to the quoting account, with a `result` it can fetch on the same host
  test "approving a quote request from Mastodon queues an Accept that Mastodon can match to its QuoteRequest",
       context do
    %{accept: accept, quote_request_id: quote_request_id} =
      receive_quote_request_and_approve(context)

    assert accept_object_id(accept) == quote_request_id
    assert @remote_actor in List.wrap(accept["to"])

    assert is_binary(accept["result"])
    assert URI.parse(accept["result"]).host == URI.parse(accept["actor"]).host
  end

  test "the QuoteAuthorization in the Accept for a quote request from Mastodon can be fetched",
       context do
    previous = Application.get_env(:activity_pub, :reject_unsigned)
    Application.put_env(:activity_pub, :reject_unsigned, false)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:activity_pub, :reject_unsigned),
        else: Application.put_env(:activity_pub, :reject_unsigned, previous)
    end)

    %{accept: %{"result" => result}, note_id: note_id} =
      receive_quote_request_and_approve(context)

    {:ok, %{data: %{"id" => quoted_ap_id}}} =
      ActivityPub.Object.get_cached(pointer: context.original_post)

    conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_req_header("accept", "application/activity+json")
      |> Phoenix.ConnTest.dispatch(
        Application.fetch_env!(:bonfire, :endpoint_module),
        :get,
        URI.parse(result).path
      )

    assert conn.status == 200
    authorization = Jason.decode!(conn.resp_body)
    assert authorization["id"] == result
    assert authorization["type"] == "QuoteAuthorization"
    assert authorization["interactingObject"] == note_id
    assert authorization["interactionTarget"] == quoted_ap_id
  end

  # Mastodon sends it again when our first answer took too long
  test "a quote request delivered again is cancelled rather than retried, and still waits for our user",
       context do
    %{received: received, quote_post_id: quote_post_id} = receive_quote_request(context)

    assert {:cancel, :already_exists} =
             ActivityPub.Federator.Workers.ReceiverWorker.perform(%Oban.Job{
               args: %{
                 "op" => "incoming_ap_doc",
                 "params" => received,
                 "repo" => repo(),
                 "signed_by" => received["actor"]
               }
             })

    assert Quotes.requested?(quote_post_id, context.original_post)
  end

  # their server fetched our post to quote it, and nobody there has to follow our user
  test "editing or deleting a post tells the server of who quoted it, also after declining the quote",
       context do
    %{request: request} = receive_quote_request(context)

    assert {:ok, _} =
             Bonfire.Social.PostContents.edit(context.user, id(context.original_post), %{
               html_body: "This is my edited content"
             })

    assert [update] = queued_activities("Update")
    assert @remote_actor in hidden_recipients(update)

    assert {:ok, _} = Quotes.reject(id(request), current_user: context.user)

    assert {:ok, _} =
             Bonfire.Social.Objects.delete(context.original_post, current_user: context.user)

    assert [delete] = queued_activities("Delete")
    assert delete["object"] == context.original_url
    assert @remote_actor in hidden_recipients(delete)
  end

  # The Decline button on the quote request notification sends `quote_reject` with the request's id, which the LiveHandler hands to `Quotes.reject/2` as the quoted post's author. Mastodon keeps the quote "Pending" until it gets a Reject whose `object` is its QuoteRequest, addressed to the quoting account.
  test "declining a quote request from Mastodon queues a Reject that Mastodon can match to its QuoteRequest",
       context do
    %{request: request, quote_request_id: quote_request_id, quote_post_id: quote_post_id} =
      receive_quote_request(context)

    assert [] == queued_activities("Reject"), "control: nothing rejected before declining"

    assert {:ok, _} = Quotes.reject(id(request), current_user: context.user)

    refute Quotes.requested?(quote_post_id, context.original_post),
           "the request should no longer be pending once declined"

    assert [reject] = queued_activities("Reject")
    assert accept_object_id(reject) == quote_request_id
    assert @remote_actor in List.wrap(reject["to"])
    assert reject["actor"] == actor_ap_id(context.user)
  end

  # FEP-044f: an accepted quote is revoked by deleting its authorization, as a Reject doesn't make that invalid for whoever checks it again
  test "revoking a quote from Mastodon that was approved deletes its authorization, and tells who quoted",
       context do
    %{accept: %{"result" => authorization_url}, note_id: note_id} =
      receive_quote_request_and_approve(context)

    assert {:ok, %{pointer_id: quote_post_id}} = ActivityPub.Object.get_cached(ap_id: note_id)
    assert quoted_ids(quote_post_id) == [id(context.original_post)], "control: approved"

    # as the "Remove quote" button does
    assert {:ok, _} =
             Quotes.reject_quote(quote_post_id, id(context.original_post),
               current_user: context.user
             )

    assert quoted_ids(quote_post_id) == []

    assert [%{"object" => ^authorization_url} = delete] = queued_activities("Delete")

    assert @remote_actor in (List.wrap(delete["to"]) ++
                               List.wrap(delete["cc"]) ++ List.wrap(delete["bcc"]))

    assert queued_activities("Reject") == []

    assert {:ok, %{data: %{"type" => "Tombstone"}}} =
             ActivityPub.Object.get_cached(ap_id: authorization_url)
  end

  # the authorization's id is made from the ids of the two posts, and the one that was deleted keeps its id
  test "approving a quote again after revoking it gives a new authorization", context do
    %{accept: %{"result" => revoked_url}, note_id: note_id} =
      receive_quote_request_and_approve(context)

    {:ok, %{pointer_id: quote_post_id}} = ActivityPub.Object.get_cached(ap_id: note_id)
    {:ok, quote_post} = Posts.read(quote_post_id, skip_boundary_check: true)

    assert {:ok, _} =
             Quotes.reject_quote(quote_post, context.original_post, current_user: context.user)

    assert {:ok, _} =
             Quotes.accept_quote(quote_post, context.original_post, current_user: context.user)

    assert quoted_ids(quote_post) == [id(context.original_post)]

    assert [new_url] = for(%{"result" => url} <- queued_accepts(), url != revoked_url, do: url)

    assert {:ok, %{data: %{"type" => "QuoteAuthorization", "interactingObject" => ^note_id}}} =
             ActivityPub.Object.get_cached(ap_id: new_url)
  end

  # Mastodon refuses an authorization that isn't by the author of the quoted post
  test "a local quote of a local post anyone may quote has an authorization by the quoted author",
       context do
    quote_post = publish_quote("Quoting this!", quotes: [publish_open_post(context.user)])

    assert {:ok, %{data: %{"quoteAuthorization" => url}}} =
             ActivityPub.Object.get_cached(pointer: id(quote_post))

    assert {:ok, %{data: authorization}} = ActivityPub.Object.get_cached(ap_id: url)
    assert authorization["attributedTo"] == actor_ap_id(context.user)
  end

  # a server that doesn't know about approvals sends no QuoteRequest, but our user is told and can take the quote back all the same
  describe "a quote of our user's post that anyone may quote, from a server that can't ask" do
    setup context do
      open_post = publish_open_post(context.user)
      url = Bonfire.Common.URIs.canonical_url(open_post, preload_if_needed: true)

      {:ok, open_post: open_post, open_url: url}
    end

    test "tells our user, who can revoke it", context do
      quote_post = receive_quote(context, %{"quoteUrl" => context.open_url})
      assert quoted_ids(quote_post) == [id(context.open_post)], "control: embedded"

      assert {:ok, %{accepted_at: %DateTime{}} = request} =
               Quotes.requested(id(quote_post), context.open_post)

      %{edges: notifications} =
        Bonfire.Social.FeedLoader.feed(:notifications, current_user: context.user)

      assert id(request) in Enum.map(notifications, & &1.activity.id)

      assert {:ok, _} =
               Quotes.reject_quote(id(quote_post), id(context.open_post),
                 current_user: context.user
               )

      assert quoted_ids(quote_post) == []
    end

    test "also when it is only linked to in the text", context do
      quote_post =
        receive_quote(context, %{
          "content" => ~s(<p>See <a href="#{context.open_url}">this</a></p>)
        })

      assert {:ok, %{accepted_at: %DateTime{}}} =
               Quotes.requested(id(quote_post), context.open_post)
    end
  end

  # control: the same decline as from Mastodon, for a quote post by a local user
  test "declining a quote request from a local user rejects it", context do
    other_user = fake_user!()

    {:ok, quote_post} =
      Posts.publish(
        current_user: other_user,
        post_attrs: %{post_content: %{html_body: "Quoting this! #{context.original_url}"}},
        boundary: "public"
      )

    assert {:ok, request} = Quotes.requested(quote_post, context.original_post),
           "control: the quote needs approval"

    assert {:ok, _} = Quotes.reject(id(request), current_user: context.user)

    refute Quotes.requested?(id(quote_post), context.original_post),
           "the request should no longer be pending once declined"

    assert [reject] = queued_activities("Reject")
    assert is_binary(accept_object_id(reject))
    assert actor_ap_id(other_user) in List.wrap(reject["to"])
  end

  defp actor_ap_id(user) do
    {:ok, actor} = ActivityPub.Actor.get_cached(pointer: user)
    actor.ap_id
  end

  # A Mastodon user quotes our user's post, which needs approval: Mastodon sends only a QuoteRequest, with the quote post inlined as `instrument`, and our user approves it as the UI does
  defp receive_quote_request_and_approve(context) do
    %{request: request, quote_request_id: quote_request_id, note_id: note_id} =
      receive_quote_request(context)

    assert [] == queued_accepts(), "control: nothing accepted before approval"

    assert {:ok, _} = Quotes.accept(id(request), current_user: context.user)

    assert [accept] = queued_accepts()
    %{accept: accept, quote_request_id: quote_request_id, note_id: note_id}
  end

  # A Mastodon user quotes our user's post, which needs approval: Mastodon sends only a QuoteRequest, with the quote post inlined as `instrument`
  defp receive_quote_request(context, note_fields \\ %{}) do
    n = System.unique_integer([:positive])
    note_id = "#{@remote_actor}/statuses/#{n}"
    quote_request_id = "#{note_id}/quote_request"

    note =
      Map.merge(
        %{
          "id" => note_id,
          "type" => "Note",
          "attributedTo" => @remote_actor,
          "content" => "<p>Quoting this!</p><p>RE: #{context.original_url}</p>",
          "quote" => context.original_url,
          "to" => context.to,
          "published" => DateTime.utc_now() |> DateTime.to_iso8601()
        },
        note_fields
      )

    mock(fn
      %{method: :get, url: @remote_actor} ->
        json(Simulate.actor_json(@remote_actor))

      %{method: :get, url: ^note_id} ->
        json(note)

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    received = %{
      "id" => quote_request_id,
      "type" => "QuoteRequest",
      "actor" => @remote_actor,
      "object" => context.original_url,
      "instrument" => note
    }

    assert {:ok, _} = ActivityPub.Federator.Transformer.handle_incoming(received)

    assert {:ok, %{pointer_id: quote_post_id}} = ActivityPub.Object.get_cached(ap_id: note_id)

    assert {:ok, request} = Quotes.requested(quote_post_id, context.original_post),
           "control: the quote needs approval"

    %{
      received: received,
      request: request,
      quote_request_id: quote_request_id,
      note_id: note_id,
      quote_post_id: quote_post_id
    }
  end

  defp queued_accepts, do: queued_activities("Accept")

  defp queued_activities(type) do
    Oban.Testing.all_enqueued(repo(), worker: ActivityPub.Federator.Workers.PublisherWorker)
    |> Enum.filter(&(&1.args["op"] == "publish"))
    |> Enum.flat_map(fn %{args: %{"activity_id" => activity_id}} ->
      case ActivityPub.Object.get_cached(id: activity_id) do
        {:ok, %{data: %{"type" => ^type} = data}} -> [data]
        _ -> []
      end
    end)
  end

  defp accept_object_id(%{"object" => %{"id" => id}}), do: id
  defp accept_object_id(%{"object" => id}), do: id

  test "rejecting a previously accepted quote removes quoteAuthorization from the AP JSON",
       context do
    other_user = fake_user!()

    # other_user creates a quote of user's post (creates a request since no direct permission)
    quote_attrs = %{
      post_content: %{html_body: "Quoting this! #{context.original_url}"}
    }

    {:ok, quote_post} =
      Posts.publish(
        current_user: other_user,
        post_attrs: quote_attrs,
        boundary: "public"
      )

    # Verify request was created
    assert {:ok, _request} = Quotes.requested(quote_post, context.original_post)

    # Accept the quote request
    {:ok, accepted_quote} = Quotes.accept_quote(quote_post, context.original_post)

    # Simulate what federation does: store quoteAuthorization on the AP object
    # (in local-only tests, the Accept doesn't go through federation so it's not stored automatically)
    {:ok, %{data: data} = ap_object} = ActivityPub.Object.get_cached(pointer: accepted_quote)
    fake_auth_url = context.original_url <> "_authorization_test123"

    {:ok, _} =
      ActivityPub.Object.do_update_existing(ap_object, %{
        data:
          data
          |> Map.put("quoteAuthorization", fake_auth_url)
          |> Map.put("quote", context.original_url)
      })

    # Verify quoteAuthorization is present
    {:ok, %{data: stored_ap_json}} = ActivityPub.Object.get_cached(pointer: accepted_quote)
    assert stored_ap_json["quoteAuthorization"] == fake_auth_url

    # Now reject the previously accepted quote
    {:ok, _} =
      Quotes.reject_quote(accepted_quote, context.original_post, current_user: context.user)

    # Verify quoteAuthorization is removed after rejection
    {:ok, %{data: rejected_ap_json}} = ActivityPub.Object.get_cached(pointer: quote_post)
    refute rejected_ap_json["quoteAuthorization"]
    refute rejected_ap_json["quote"]

    # Verify quote relationship is removed
    quote_tags = Bonfire.Social.Tags.list_tags_quote(quote_post)
    assert quote_tags == []
  end

  # the quote_reject event passes the request's id, so the request is looked up as the author, on a post a guest can't see
  test "the author can reject a quote request by its id on a post guests can't see" do
    author = fake_user!()

    {:ok, original_post} =
      Posts.publish(
        current_user: author,
        post_attrs: %{post_content: %{html_body: "For locals only"}},
        boundary: "local"
      )

    refute Bonfire.Boundaries.can?(nil, :see, original_post), "control: hidden from guests"

    original_url = Bonfire.Common.URIs.canonical_url(original_post, preload_if_needed: true)
    other_user = fake_user!()

    {:ok, quote_post} =
      Posts.publish(
        current_user: other_user,
        post_attrs: %{post_content: %{html_body: "Quoting this! #{original_url}"}},
        boundary: "public"
      )

    assert {:ok, request} = Quotes.requested(quote_post, original_post), "control: a request"

    assert {:ok, _} = Quotes.reject(id(request), current_user: author)
    refute Quotes.requested?(id(quote_post), original_post)
  end

  # The quoted author revokes an authorization we already hold: checking it again fetches it from their server, which now serves a `Tombstone`. Before a fetch stored what it fetched, the copy we held came back instead, and the revoked quote still verified.
  test "a quote authorization we hold, revoked at its origin, no longer verifies", context do
    n = System.unique_integer([:positive])
    quoted_id = "#{@remote_actor}/statuses/quoted-#{n}"
    auth_url = "#{@remote_actor}/quote_authorizations/#{n}"

    mock(fn
      %{method: :get, url: @remote_actor} ->
        json(Simulate.actor_json(@remote_actor))

      %{method: :get, url: ^auth_url} ->
        json(%{"id" => auth_url, "type" => "Tombstone", "formerType" => "QuoteAuthorization"})

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    # the remote post being quoted
    assert {:ok, %{pointer: quoted}} =
             ActivityPub.Federator.Transformer.handle_incoming(%{
               "type" => "Create",
               "id" => quoted_id <> "/activity",
               "actor" => @remote_actor,
               "to" => context.to,
               "object" => %{
                 "id" => quoted_id,
                 "type" => "Note",
                 "attributedTo" => @remote_actor,
                 "content" => "a remote post, about to be quoted",
                 "to" => context.to
               }
             })

    # our user's quote of it, carrying the authorization Karen gave
    {:ok, quote_post} =
      Posts.publish(
        current_user: context.user,
        post_attrs: %{post_content: %{html_body: "quoting it"}},
        boundary: "public"
      )

    {:ok, %{data: quote_data} = quote_ap} = ActivityPub.Object.get_cached(pointer: quote_post)

    ActivityPub.Object.do_update_existing(quote_ap, %{
      data: quote_data |> Map.put("quote", quoted_id) |> Map.put("quoteAuthorization", auth_url)
    })

    # the authorization as we got it before it was revoked: a valid one
    assert {:ok, _} =
             ActivityPub.Object.insert(
               %{
                 "id" => auth_url,
                 "type" => "QuoteAuthorization",
                 "attributedTo" => @remote_actor,
                 "interactingObject" => quote_data["id"],
                 "interactionTarget" => quoted_id
               },
               false
             )

    assert {:not_authorized, _reason} = Quotes.verify_quote_authorization(quote_post, quoted),
           "the authorization was revoked at its origin, but the copy we held still made the quote look authorized"
  end

  test "ap_quote_fields uses stored fields even when quote tags are missing (cross-instance scenario)",
       context do
    # This simulates what happens in dance tests: the AP object has quote + quoteAuthorization
    # stored from an Accept's result, but list_tags_quote returns empty because the tags
    # are in a different repo context.
    user = fake_user!()

    # Create a plain post (NOT a quote — no quote tags)
    {:ok, post} =
      Posts.publish(
        current_user: user,
        post_attrs: %{post_content: %{html_body: "A post"}},
        boundary: "public"
      )

    # Manually store quote + quoteAuthorization on the AP object
    # (simulating what store_quote_authorization_on_ap_object does after receiving Accept)
    fake_quote_url = context.original_url
    fake_auth_url = "https://remote.example/auth/xyz"

    {:ok, %{data: data} = ap_object} = ActivityPub.Object.get_cached(pointer: post)

    ActivityPub.Object.do_update_existing(ap_object, %{
      data:
        data
        |> Map.put("quote", fake_quote_url)
        |> Map.put("quoteAuthorization", fake_auth_url)
    })

    # ap_quote_fields should still return the stored fields even with no quote tags
    {:ok, actor} = ActivityPub.Actor.get_cached(pointer: user.id)
    {quote_fields, _quote_tags} = Quotes.ap_quote_fields(actor, post)

    assert quote_fields["quote"] == fake_quote_url,
           "quote field should be preserved from stored AP object data"

    assert quote_fields["quoteAuthorization"] == fake_auth_url,
           "quoteAuthorization should be preserved from stored AP object data"
  end

  test "skips quote creation when user doesn't have permission to request", context do
    # Block the other user from the original post's creator
    other_user = fake_user!()

    # Define boundaries that don't allow the other user to request quotes
    {:ok, _} = Bonfire.Boundaries.Blocks.block(other_user, current_user: context.user)

    quote_attrs = %{
      post_content: %{
        html_body: "Great post! #{context.original_url}"
      }
    }

    {:ok, quote_post} =
      Posts.publish(
        current_user: other_user,
        post_attrs: quote_attrs,
        boundary: "public"
      )
      |> repo().maybe_preload([:post_content, :tags, :media])

    # Verify the post was created correctly but without quote relationship
    assert quote_post.post_content.html_body =~ "Great post!"
    quote_tags = Bonfire.Social.Tags.list_tags_quote(quote_post)
    assert quote_tags == []

    # Verify no request was created either
    refute Quotes.requested?(quote_post, context.original_post)

    assert [] = quote_post.media

    ## Check ActivityPub representation to verify quote is not included 

    # Fetch the ActivityPub JSON representation
    {:ok, %{data: ap_json}} =
      ActivityPub.Object.get_cached(pointer: quote_post)
      |> debug("ActivityPub object for local quote post")

    # Verify the quote field is NOT present
    refute ap_json["quote"] == context.original_url

    # When user quotes their own post no authorization stamp is required, but we currently add one anyway
    refute ap_json["quoteAuthorization"]

    # Verify FEP-e232 Link tag compatibility
    link_tags =
      (ap_json["tag"] || [])
      |> Enum.filter(fn tag ->
        is_map(tag) and
          tag["type"] == "Link" and
          tag["rel"] == "https://misskey-hub.net/ns#_misskey_quote" and
          tag["href"] == context.original_url
      end)

    refute length(link_tags) > 0
  end
end
