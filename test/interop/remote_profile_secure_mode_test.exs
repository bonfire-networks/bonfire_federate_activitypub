defmodule Bonfire.Federate.ActivityPub.RemoteProfileSecureModeTest do
  @moduledoc """
  The profile page (`/@handle`) of a remote Mastodon actor shaped like `@neodb@mastodon.online`, viewed by a local user. Its server runs secure mode (authorized fetch): it answers a GET with no HTTP signature with `401 {"error":"Request not signed"}`. The profile must render with its feed, and Follow must work, without the LiveView dying ("Offline - waiting to reconnect").

  The actor has what neodb's has: profile fields (`PropertyValue`), alt text on its avatar, an empty header description, h-card mentions of other servers' users in its bio, and an `interactionPolicy`. Its feed has a plain post, an edited post, a quote post with its `QuoteAuthorization` stamp (FEP-044f), and a boost of another server's post.

  Every case also runs against a server that does not require signatures, as the control that the path works at all.
  """
  use Bonfire.Federate.ActivityPub.ConnCase, async: false
  @moduletag :federation

  import Tesla.Mock
  alias Bonfire.Federate.ActivityPub.Adapter
  alias Bonfire.Federate.ActivityPub.Simulate, as: APSimulate
  alias ActivityPub.Federator.Transformer

  @public "https://www.w3.org/ns/activitystreams#Public"

  # the server that requires signatures, and the control that does not
  @hosts [secure: "secure.local", open: "mocked.local"]

  # the author of the posts that neodb quotes and boosts, on a third server
  @other "https://other.local/users/writer"
  @quoted "#{@other}/statuses/quoted"
  @boosted "#{@other}/statuses/boosted"

  defp actor_id(host), do: "https://#{host}/users/neodb"

  setup do
    # the feed holds 4 activities, and the test env's page is 2
    Process.put([:bonfire, :default_pagination_limit], 10)

    served =
      for {_, host} <- @hosts, reduce: %{} do
        acc ->
          actor = actor_id(host)

          Map.merge(acc, %{
            actor => neodb_actor(host),
            "https://#{host}/.well-known/webfinger?resource=acct%3Aneodb%40#{host}" =>
              webfinger(host)
          })
      end
      |> Map.merge(%{
        @other => APSimulate.actor_json(@other, "writer"),
        @quoted => note(@other, @quoted, "The post neodb quotes"),
        @boosted => note(@other, @boosted, "The post neodb boosts"),
        "#{@other}/quote_authorizations/secure" => quote_authorization(:secure),
        "#{@other}/quote_authorizations/open" => quote_authorization(:open)
      })

    mock_global(fn
      %{method: :get, url: url, headers: headers} ->
        cond do
          # secure mode: an actor or object on secure.local needs a signed GET, WebFinger does not
          String.starts_with?(url, "https://secure.local/users/") and
              !List.keyfind(headers, "signature", 0) ->
            %Tesla.Env{status: 401, body: ~s({"error":"Request not signed"})}

          is_map(served[url]) ->
            json(served[url])

          true ->
            %Tesla.Env{status: 404, body: ""}
        end

      %{method: :post} ->
        %Tesla.Env{status: 202, body: ""}
    end)

    account = fake_account!()
    me = fake_user!(account)

    {:ok, conn: conn(user: me, account: account), me: me}
  end

  for {kind, host} <- @hosts do
    @kind kind
    @host host

    test "#{kind}: the profile of a known actor shows its feed, and Follow works", %{
      conn: conn,
      me: me
    } do
      actor = actor_id(@host)

      assert {:ok, remote} = Adapter.maybe_create_remote_actor(%{"id" => actor}),
             "control: the actor is fetched with a signed GET and stored"

      receive_feed!(@kind, actor)

      session =
        conn
        |> visit(Bonfire.Common.URIs.path(remote))
        |> wait_async()
        |> assert_has_or_open_browser("article", text: "A plain post by neodb (#{@kind})")
        |> assert_has("article", text: "An edited post by neodb, after the edit (#{@kind})")
        |> assert_has("article", text: "A quote post by neodb (#{@kind})")
        |> assert_has("article", text: "The post neodb boosts")

      session
      |> click_button("button[data-id=follow]", "Follow")
      |> wait_async()
      |> assert_has("button", text: "Following")

      assert Bonfire.Social.Graph.Follows.following?(me, remote) or
               Bonfire.Social.Graph.Follows.requested?(me, remote)
    end

    test "#{kind}: the profile of an actor seen for the first time, opened by its handle, renders",
         %{conn: conn} do
      conn
      |> visit("/@neodb@#{@host}")
      |> wait_async()
      |> assert_has_or_open_browser("main", text: "NeoDB - Open Source Culture Hub")
    end
  end

  describe "neodb's real outbox, as fedizen.net receives it" do
    # captured 2026-12-15 from mastodon.online (outbox page 1, the posts it boosts and quotes, their stamps and authors), and from fedizen.net (the 2 posts neodb replies to)
    @captured Path.join([__DIR__, "..", "fixtures", "captured", "neodb"])
    @neodb "https://mastodon.online/users/neodb"

    # fedizen.net's people and posts in the capture, each replaced by a local one here
    @strypey "https://fedizen.net/pub/person/01M4SZ8F2810WD2986YRVHMV9Z"
    @deadsuperhero "https://fedizen.net/pub/person/01M4817C2S71ST9DCDVPG1XESJ"
    @thanks_post "https://fedizen.net/pub/objects/01M9P37T1KRDVVDTDPC8R13H6Q"
    @reply_post "https://fedizen.net/pub/objects/01M9MCQS5S8TENV7YVXWYYRP2C"

    # reads captured fixtures that aren't committed
    @tag Bonfire.Common.RuntimeConfig.skip_in_ci()
    test "strypey on fedizen.net opens neodb's profile, whose posts reply to theirs" do
      # every activity on the page on one profile page (prod pages hold 20, the test env caps at 20)
      Process.put([:bonfire, :default_pagination_limit], 100)
      Process.put([:bonfire, :pagination_hard_max_limit], 100)

      strypey_account = fake_account!()
      strypey = fake_user!(strypey_account)
      deadsuperhero = fake_user!()

      {:ok, opening} =
        Bonfire.Posts.publish(
          current_user: strypey,
          post_attrs: %{post_content: %{html_body: "Is it a bug? Following neodb shows Offline"}},
          boundary: "public"
        )

      {:ok, reply} =
        Bonfire.Posts.publish(
          current_user: deadsuperhero,
          post_attrs: %{
            reply_to_id: id(opening),
            post_content: %{html_body: "Looking into the neodb follow"}
          },
          boundary: "public"
        )

      {:ok, thanks} =
        Bonfire.Posts.publish(
          current_user: strypey,
          post_attrs: %{post_content: %{html_body: "Thanks neodb for the info"}},
          boundary: "public"
        )

      # deliberate lazy callers: freshly-published posts and new users haven't preloaded :peered
      local = %{
        @strypey => Bonfire.Common.URIs.canonical_url(strypey, preload_if_needed: true),
        @deadsuperhero =>
          Bonfire.Common.URIs.canonical_url(deadsuperhero, preload_if_needed: true),
        @thanks_post => Bonfire.Common.URIs.canonical_url(thanks, preload_if_needed: true),
        @reply_post => Bonfire.Common.URIs.canonical_url(reply, preload_if_needed: true)
      }

      served =
        for file <- File.ls!(@captured), file != "outbox_p1.json", into: %{} do
          doc = captured!(file, local)
          {doc["id"], doc}
        end
        |> Map.merge(%{
          @neodb => neodb_actor_at(@neodb),
          # mastodon.social needs a signed GET for its actors too, so this one was not captured
          "https://mastodon.social/users/kepano" =>
            APSimulate.actor_json("https://mastodon.social/users/kepano", "kepano")
        })

      mock_global(fn
        %{method: :get, url: url} ->
          if is_map(served[url]), do: json(served[url]), else: %Tesla.Env{status: 404, body: ""}

        %{method: :post} ->
          %Tesla.Env{status: 202, body: ""}
      end)

      assert {:ok, neodb} = Adapter.maybe_create_remote_actor(%{"id" => @neodb})

      results =
        for activity <- captured!("outbox_p1.json", local)["orderedItems"] do
          {activity["id"], Transformer.handle_incoming(activity)}
        end

      failed = for {id, result} <- results, !match?({:ok, _}, result), do: {id, result}

      assert failed == [],
             "every activity on the outbox page is received; these were not: #{inspect(failed, pretty: true)}"

      # control: the condition only fedizen.net has, neodb's replies threaded under its own local posts
      for {neodb_reply, local_parent} <- [
            {"#{@neodb}/statuses/117771993355247645", reply},
            {"#{@neodb}/statuses/117782699323546096", thanks}
          ] do
        assert {:ok, %{pointer_id: reply_id}} = ActivityPub.Object.get_cached(ap_id: neodb_reply)

        assert %{reply_to_id: reply_to_id} =
                 repo().get(Bonfire.Data.Social.Replied, reply_id),
               "neodb's reply #{neodb_reply} is stored as a reply"

        assert reply_to_id == id(local_parent),
               "neodb's reply #{neodb_reply} is threaded under the local post"
      end

      # the local object each activity shows: its post for a Create, the boosted post for an Announce
      object_ids =
        for activity <- captured!("outbox_p1.json", local)["orderedItems"] do
          ap_id =
            case activity do
              %{"type" => "Announce", "object" => object} when is_binary(object) -> object
              %{"object" => %{"id" => object}} -> object
            end

          assert {:ok, %{pointer_id: object_id}} = ActivityPub.Object.get_cached(ap_id: ap_id)
          assert is_binary(object_id), "#{ap_id} is linked to a local record"
          object_id
        end

      bystander_account = fake_account!()
      bystander = fake_user!(bystander_account)

      # strypey, who is in the thread, and someone on the same instance who is not
      for conn <- [
            conn(user: strypey, account: strypey_account),
            conn(user: bystander, account: bystander_account)
          ] do
        session =
          conn
          |> visit(Bonfire.Common.URIs.path(neodb))
          |> wait_async()
          # neodb's 2 replies to fedizen.net's posts: the first has a bare `Link` attachment
          |> assert_has_or_open_browser("article", text: "which was the most active fork")
          |> assert_has("article", text: "multiple identities under multiple domains")

        # each of the 20 activities on the outbox page is rendered in the profile feed
        for object_id <- object_ids do
          assert_has(session, "article[data-object_id='#{object_id}']")
        end
      end
    end
  end

  # a captured document, with fedizen.net's URLs replaced by the local ones
  defp captured!(file, local) do
    text = File.read!(Path.join(@captured, file))

    local
    |> Enum.reduce(text, fn {fedizen_url, local_url}, text ->
      String.replace(text, fedizen_url, local_url)
    end)
    |> Jason.decode!()
  end

  # neodb's posts as Mastodon sends them, each received the way a follower's instance gets it
  defp receive_feed!(kind, actor) do
    plain = note(actor, "#{actor}/statuses/plain", "A plain post by neodb (#{kind})")
    assert {:ok, _} = Transformer.handle_incoming(create(actor, plain))

    edited = note(actor, "#{actor}/statuses/edited", "An edited post by neodb (#{kind})")
    assert {:ok, _} = Transformer.handle_incoming(create(actor, edited))

    assert {:ok, _} =
             Transformer.handle_incoming(
               update(
                 actor,
                 Map.merge(edited, %{
                   "content" => "<p>An edited post by neodb, after the edit (#{kind})</p>",
                   "updated" => "2026-12-03T23:10:00Z"
                 })
               )
             )

    quote_post =
      note(actor, "#{actor}/statuses/quote", "A quote post by neodb (#{kind})")
      |> Map.merge(%{
        "quote" => @quoted,
        "_misskey_quote" => @quoted,
        "quoteUri" => @quoted,
        "quoteAuthorization" => "#{@other}/quote_authorizations/#{kind}",
        "content" =>
          "<p class=\"quote-inline\">RE: <a href=\"#{@quoted}\">#{@quoted}</a></p><p>A quote post by neodb (#{kind})</p>"
      })

    assert {:ok, _} = Transformer.handle_incoming(create(actor, quote_post))

    assert {:ok, _} =
             Transformer.handle_incoming(%{
               "@context" => "https://www.w3.org/ns/activitystreams",
               "id" => "#{actor}/statuses/boost/activity",
               "type" => "Announce",
               "actor" => actor,
               "to" => [@public],
               "cc" => ["#{actor}/followers", @other],
               "object" => @boosted,
               "published" => "2026-12-07T14:40:38Z"
             })
  end

  # the stamp the quoted author's server issues for neodb's quote (FEP-044f, as Mastodon 4.5 sends it)
  defp quote_authorization(kind) do
    actor = actor_id(@hosts[kind])

    %{
      "@context" => [
        "https://www.w3.org/ns/activitystreams",
        %{
          "QuoteAuthorization" => "https://w3id.org/fep/044f#QuoteAuthorization",
          "gts" => "https://gotosocial.org/ns#",
          "interactingObject" => %{"@id" => "gts:interactingObject", "@type" => "@id"},
          "interactionTarget" => %{"@id" => "gts:interactionTarget", "@type" => "@id"}
        }
      ],
      "id" => "#{@other}/quote_authorizations/#{kind}",
      "type" => "QuoteAuthorization",
      "attributedTo" => @other,
      "interactingObject" => "#{actor}/statuses/quote",
      "interactionTarget" => @quoted
    }
  end

  defp neodb_actor(host), do: neodb_actor_at(actor_id(host))

  # neodb's actor needs a signed GET, so it is rebuilt from its public API record (`/api/v1/accounts/lookup?acct=neodb`)
  defp neodb_actor_at(actor) do
    host = URI.parse(actor).host

    APSimulate.actor_json(actor, "neodb", %{
      "name" => "NeoDB - Open Source Culture Hub",
      "summary" =>
        "<p>NeoDB is a free, open-source software and decentralized community to review, discover and discuss books, movies, music, podcasts, games and performances.</p><p><a href=\"https://neodb.social\" target=\"_blank\" rel=\"nofollow noopener\" translate=\"no\"><span class=\"invisible\">https://</span><span class=\"\">neodb.social</span><span class=\"invisible\"></span></a> - flagship server, admin: <span class=\"h-card\" translate=\"no\"><a href=\"https://mastodon.social/@neodb\" class=\"u-url mention\">@<span>neodb</span></a></span> </p><p><a href=\"https://eggplant.place\" target=\"_blank\" rel=\"nofollow noopener\" translate=\"no\"><span class=\"invisible\">https://</span><span class=\"\">eggplant.place</span><span class=\"invisible\"></span></a> - adventurous server running dev version, admin: <span class=\"h-card\" translate=\"no\"><a href=\"https://eggplant.place/@aubergine/\" class=\"u-url mention\">@<span>aubergine</span></a></span></p>",
      "discoverable" => true,
      "indexable" => true,
      "manuallyApprovesFollowers" => false,
      "published" => "2021-09-15T00:00:00Z",
      "featured" => "#{actor}/collections/featured",
      "featuredTags" => "#{actor}/collections/tags",
      "interactionPolicy" => %{
        "canFeature" => %{"automaticApproval" => [@public], "manualApproval" => []}
      },
      "icon" => %{
        "type" => "Image",
        "mediaType" => "image/png",
        "url" => "https://#{host}/avatars/neodb.png",
        "name" => "neodb logo"
      },
      "image" => %{
        "type" => "Image",
        "mediaType" => "image/png",
        "url" => "https://#{host}/headers/neodb.png",
        "name" => ""
      },
      "attachment" => [
        property("Documentation", "https://neodb.net"),
        property("Source Code", "https://github.com/neodb-social"),
        property("Donation", "https://ko-fi.com/neodb")
      ],
      "tag" => []
    })
  end

  defp property(name, url) do
    %{
      "type" => "PropertyValue",
      "name" => name,
      "value" =>
        "<a href=\"#{url}\" target=\"_blank\" rel=\"nofollow noopener me\" translate=\"no\"><span class=\"invisible\">https://</span><span class=\"\">#{String.replace_prefix(url, "https://", "")}</span><span class=\"invisible\"></span></a>"
    }
  end

  defp webfinger(host) do
    actor = actor_id(host)

    %{
      "subject" => "acct:neodb@#{host}",
      "aliases" => ["https://#{host}/@neodb", actor],
      "links" => [
        %{
          "rel" => "http://webfinger.net/rel/profile-page",
          "type" => "text/html",
          "href" => "https://#{host}/@neodb"
        },
        %{"rel" => "self", "type" => "application/activity+json", "href" => actor}
      ]
    }
  end

  defp note(actor, id, text) do
    %{
      "id" => id,
      "type" => "Note",
      "attributedTo" => actor,
      "content" => "<p>#{text}</p>",
      "published" => "2026-12-01T10:00:00Z",
      "to" => [@public],
      "cc" => ["#{actor}/followers"],
      "interactionPolicy" => %{"canQuote" => %{"automaticApproval" => [@public]}}
    }
  end

  defp create(actor, note) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{note["id"]}/activity",
      "type" => "Create",
      "actor" => actor,
      "to" => note["to"],
      "cc" => note["cc"],
      "object" => note,
      "published" => note["published"]
    }
  end

  defp update(actor, note) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{note["id"]}#updates/1",
      "type" => "Update",
      "actor" => actor,
      "to" => note["to"],
      "cc" => note["cc"],
      "object" => note
    }
  end
end
