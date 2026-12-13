defmodule Bonfire.Federate.ActivityPub.C2SCategoryTagsTest do
  @moduledoc """
  The tags of an `Event` that a local user posts to their own outbox (C2S).

  It becomes a native `Bonfire.Gatherings.Event`, and the items of its `tag` have to become real tags of it, on a create and on an update.
  """
  # `@moduletag :federation` comes with this case
  use Bonfire.Federate.ActivityPub.ConnCase, async: false
  import Bonfire.Classify.Simulate

  @content_type "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\""

  setup do
    user = fake_user!()

    {:ok, conn: build_conn(), user: user, username: user.character.username}
  end

  defp event_doc(tags) do
    %{
      "type" => "Event",
      "name" => "Jazz Night",
      "content" => "Come along",
      "startTime" => "2026-08-21T15:47:13Z",
      "to" => ["https://www.w3.org/ns/activitystreams#Public"],
      "tag" => tags
    }
  end

  # an event as Lauti emits it: its test "category and topic" (`service/activitypub/event_test.go` at 5b2c7b66, after Lauti renamed `HashTag` to `Hashtag`), with a concrete base URL, and without the `likes` and `shares` collections, which are not part of what a client posts
  defp lauti_event(base) do
    %{
      "@context" => [
        "https://www.w3.org/ns/activitystreams",
        "https://w3id.org/fep/8a8e",
        "https://w3id.org/fep/9b2b",
        "https://schema.org",
        "https://purl.archive.org/miscellany"
      ],
      "type" => "Event",
      "to" => ["https://www.w3.org/ns/activitystreams#Public"],
      "joinMode" => "none",
      "displayEndTime" => "false",
      "eventStatus" => "EventScheduled",
      "id" => base <> "/event/0",
      "url" => base <> "/event/0",
      "timezone" => "Europe/Berlin",
      "location" => %{"address" => "Placa 1", "name" => "Placa", "type" => "Place"},
      "name" => "may day",
      "content" => "solidarity will win",
      "organizers" => %{"totalItems" => 1, "items" => [%{"name" => "Rote Hilfe"}]},
      "startTime" => "2026-05-01T13:12:00Z",
      "tag" => [
        %{"type" => "Hashtag", "name" => "#mayday", "href" => base <> "?tags=mayday"},
        %{"type" => "Hashtag", "name" => "#solidarity", "href" => base <> "?tags=solidarity"},
        %{
          "id" => base <> "/category/0",
          "type" => "Category",
          "inScheme" => "https://w3id.org/fep/9b2b#Form",
          "name" => "bar",
          "content" => "bar description"
        },
        %{
          "id" => base <> "/topic/0",
          "type" => "Category",
          "inScheme" => "https://w3id.org/fep/9b2b#Topic",
          "name" => "foo",
          "content" => "foo description"
        }
      ],
      "image" => %{
        "type" => "Image",
        "url" => %{
          "type" => "Link",
          "href" => base <> "/api/v1/media/mayday.jpg",
          "name" => "a picture"
        }
      }
    }
  end

  # posts as the local user, as `actor_delegation_test.exs` does for a non-delegated client
  defp post_event(conn, user, username, tags),
    do: post_doc(conn, user, username, event_doc(tags))

  defp post_doc(conn, user, username, doc) do
    conn
    |> assign(:current_user, user)
    |> put_req_header("content-type", @content_type)
    |> post("#{ActivityPub.Utils.ap_base_url()}/actors/#{username}/outbox", doc)
  end

  # the native event that the posted `Event` became, with its tags
  defp posted_activity(conn) do
    resp = json_response(conn, 201)

    object_ap_id =
      case resp["object"] do
        %{"id" => id} -> id
        id when is_binary(id) -> id
      end

    {:ok, object} = ActivityPub.Object.get_cached(ap_id: object_ap_id)

    assert object.pointer_id,
           "the AP object was stored but never linked to an object on the host"

    object.pointer_id
    |> Bonfire.Common.Needles.get!(skip_boundary_check: true)
    |> repo().maybe_preload(tags: [:named, :character])
  end

  # the tags of the activity that are categories, as the categories themselves
  defp tagged_categories(activity) do
    activity.tags
    |> Enum.map(&Bonfire.Common.Needles.get!(&1.id, skip_boundary_check: true))
    |> Enum.filter(&match?(%Bonfire.Classify.Category{}, &1))
    |> repo().maybe_preload(:profile)
  end

  describe "a local user's Event posted to their outbox" do
    # a baseline, expected GREEN before any change: nothing tests `maybe_cast_tags` today (`hashtag_handling_test.exs` covers Posts only), and every later step edits it
    # (struct-free patterns, as `bonfire_gatherings` may not be there; skipped then)
    # tagged only without gatherings: any `:skip` tag excludes a test, even `skip: false`
    if !Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings),
      do: @tag(skip: "needs bonfire_gatherings")

    test "has its Hashtag tag tagged", %{conn: conn, user: user, username: username} do
      conn = post_event(conn, user, username, [%{"type" => "Hashtag", "name" => "#jazz"}])

      assert conn.status == 201

      # assert %Bonfire.Data.Social.APActivity{} = activity = posted_activity(conn)
      assert %{__struct__: Bonfire.Gatherings.Event} = activity = posted_activity(conn)

      hashtag_names =
        activity.tags
        |> Enum.filter(&is_nil(e(&1, :character, nil)))
        |> Enum.map(&e(&1, :named, :name, nil))

      assert "jazz" in hashtag_names
    end

    # tagged only without gatherings: any `:skip` tag excludes a test, even `skip: false`
    if !Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings),
      do: @tag(skip: "needs bonfire_gatherings")

    test "has the local topic its Category tag names tagged",
         %{conn: conn, user: user, username: username} do
      topic = fake_category!(user, nil, %{type: :topic, name: "Jazz"})
      iri = Bonfire.Me.Characters.character_url(topic)

      conn =
        post_event(conn, user, username, [%{"type" => "Category", "id" => iri, "name" => "Jazz"}])

      assert conn.status == 201

      # assert %Bonfire.Data.Social.APActivity{} = activity = posted_activity(conn)
      assert %{__struct__: Bonfire.Gatherings.Event} = activity = posted_activity(conn)

      assert topic.id in Enum.map(activity.tags, & &1.id)
    end

    test "keeps the local topic tagged through an Update that names it, and drops it when the Update does not",
         %{conn: conn, user: user, username: username} do
      topic = fake_category!(user, nil, %{type: :topic, name: "Jazz"})
      iri = Bonfire.Me.Characters.character_url(topic)
      category = %{"type" => "Category", "id" => iri, "name" => "Jazz"}

      created = post_event(conn, user, username, [category])
      assert created.status == 201
      assert topic.id in Enum.map(posted_activity(created).tags, & &1.id), "tagged as it arrived"

      object_id =
        case json_response(created, 201)["object"] do
          %{"id" => id} -> id
          id when is_binary(id) -> id
        end

      update = fn tags ->
        %{
          "type" => "Update",
          "object" => Map.merge(event_doc(tags), %{"id" => object_id, "name" => "Jazz Night 2"})
        }
      end

      still = post_doc(build_conn(), user, username, update.([category]))
      assert still.status == 201

      assert topic.id in Enum.map(posted_activity(still).tags, & &1.id),
             "kept by an Update that names it"

      dropped = post_doc(build_conn(), user, username, update.([]))
      assert dropped.status == 201

      refute topic.id in Enum.map(posted_activity(dropped).tags, & &1.id),
             "dropped by an Update that does not"
    end

    # (the matching is in gatherings' ingest; skipped without it)
    # tagged only without gatherings: any `:skip` tag excludes a test, even `skip: false`
    if !Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings),
      do: @tag(skip: "needs bonfire_gatherings")

    test "is tagged with the topic of an FEP-8a8e value when its Category tag has that value's name, and makes no topic of its own",
         %{conn: conn, user: user, username: username} do
      conn =
        post_event(conn, user, username, [
          %{
            "type" => "Category",
            "id" => "https://lauti.example/category/7",
            "inScheme" => "https://w3id.org/fep/9b2b#Form",
            "name" => "Music"
          },
          # its translated label matches too
          %{"type" => "Category", "name" => "food & drink"}
        ])

      assert conn.status == 201

      assert ["food_drink_events", "music_events"] ==
               conn
               |> posted_activity()
               |> tagged_categories()
               |> repo().maybe_preload(:character)
               |> Enum.map(& &1.character.username)
               |> Enum.sort()

      # no topic named after it beside the value's
      assert {:error, _} = Bonfire.Classify.Categories.get("music", skip_boundary_check: true)
    end

    # a category of its own: the fixtures migration has already made the default ones, and one made already skips the check on its parent
    if !Bonfire.Common.Extend.extension_enabled?(:bonfire_label),
      do: @tag(skip: "needs bonfire_label")

    test "is tagged with a new label under the \"Events\" label when its value is one the instance makes a label, though the poster may not create under that label",
         %{conn: conn, user: user, username: username} do
      Process.put(
        [:bonfire_gatherings, Bonfire.Gatherings.Events, :categories],
        BALLET: [name: "Ballet", icon: "ph:person-simple-run-fill", label: true]
      )

      conn = post_event(conn, user, username, [%{"type" => "Category", "name" => "Ballet"}])

      assert conn.status == 201

      assert [label] = conn |> posted_activity() |> tagged_categories()
      assert label.type == :label

      assert repo().preload(label, :tree).tree.parent_id ==
               Bonfire.Gatherings.EventCategories.events_label_id()
    end

    test "has a new local topic tagged for a Category tag with no id",
         %{conn: conn, user: user, username: username} do
      conn = post_event(conn, user, username, [%{"type" => "Category", "name" => "Poetry"}])

      assert conn.status == 201

      assert [topic] = conn |> posted_activity() |> tagged_categories()

      assert topic.type == :topic
      assert topic.profile.name == "Poetry"
    end

    test "has a new local topic tagged for a Category tag whose id is not ours, and does not keep that id",
         %{conn: conn, user: user, username: username} do
      iri = "https://lauti.example/category/0"

      conn =
        post_event(conn, user, username, [
          %{"type" => "Category", "id" => iri, "name" => "Poetry"}
        ])

      assert conn.status == 201

      assert [topic] = conn |> posted_activity() |> tagged_categories()

      assert topic.type == :topic
      assert topic.profile.name == "Poetry"
      assert {:error, _} = Bonfire.Federate.ActivityPub.Peered.get_by_uri(iri)
    end

    test "tags a Lauti event's hashtags and makes a local topic of each of its categories",
         %{conn: conn, user: user, username: username} do
      conn = post_doc(conn, user, username, lauti_event("https://lauti.example"))

      assert conn.status == 201

      activity = posted_activity(conn)

      hashtag_names =
        activity.tags
        |> Enum.filter(&is_nil(e(&1, :character, nil)))
        |> Enum.map(&e(&1, :named, :name, nil))

      assert "mayday" in hashtag_names
      assert "solidarity" in hashtag_names

      topics = tagged_categories(activity)

      assert ["bar", "foo"] == topics |> Enum.map(& &1.profile.name) |> Enum.sort()

      if Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings) do
        # its category ("bar", `#Form`, what kind of event) is a topic; its topic ("foo", `#Topic`, what it is about) is a label, under the "Events" label. Both named as the event category topics are (options gatherings' ingest passes)
        topics = repo().maybe_preload(topics, [:character, :tree])

        assert %{type: :topic, character: %{username: "bar_events"}} =
                 Enum.find(topics, &(&1.profile.name == "bar"))

        assert %{
                 type: :label,
                 character: %{username: "foo_events"},
                 tree: %{parent_id: "1ABE1SF0REVENTSANDGATHER1N"}
               } = Enum.find(topics, &(&1.profile.name == "foo"))
      else
        # without it, stored as an APActivity, both are plain topics
        assert Enum.all?(topics, &(&1.type == :topic))
      end
    end

    test "puts a Lauti event in the feed of each topic made from its categories",
         %{conn: conn, user: user, username: username} do
      conn = post_doc(conn, user, username, lauti_event("https://lauti.example"))

      assert conn.status == 201

      activity = posted_activity(conn)

      topics = activity |> tagged_categories() |> repo().maybe_preload(:character)

      # the precondition: both topics exist, so the loop below checks two feeds and not none
      assert ["bar", "foo"] == topics |> Enum.map(& &1.profile.name) |> Enum.sort()

      for topic <- topics do
        feed =
          Bonfire.Social.FeedLoader.feed(%{feed_ids: [topic.character.outbox_id]},
            current_user: user
          )

        assert Bonfire.Social.FeedLoader.feed_contains?(feed, activity, current_user: user),
               "the event is not in the feed of the topic #{topic.profile.name}"
      end
    end

    test "reuses the topics of an earlier post of the same categories, and makes none new",
         %{conn: conn, user: user, username: username} do
      topic_ids = fn conn ->
        conn |> posted_activity() |> tagged_categories() |> Enum.map(& &1.id) |> Enum.sort()
      end

      first = post_doc(conn, user, username, lauti_event("https://lauti.example"))
      assert first.status == 201

      second = post_doc(build_conn(), user, username, lauti_event("https://lauti.example"))
      assert second.status == 201

      first_ids = topic_ids.(first)

      assert length(first_ids) == 2
      assert first_ids == topic_ids.(second)
    end

    # not built yet: `content` is where Lauti puts a category's description (9b2b says `summary`), and the topic is made from the name alone, so it has no summary. Parked until the topics are made from the whole item.
    @tag :skip
    test "keeps the description of a Lauti category as the summary of its topic",
         %{conn: conn, user: user, username: username} do
      conn = post_doc(conn, user, username, lauti_event("https://lauti.example"))

      assert conn.status == 201

      summaries =
        conn |> posted_activity() |> tagged_categories() |> Enum.map(& &1.profile.summary)

      assert ["bar description", "foo description"] == Enum.sort(summaries)
    end

    # records the defaults of open point 3a of `plans/events-categories.md`: the poster is the creator of the topic, so holds `:administer` and may tag it, and the default boundary of a top-level topic lets every local user follow it but not tag it
    test "creates a topic that its poster may tag, the instance's moderators administer, and any other local user may follow but not tag",
         %{conn: conn, user: user, username: username} do
      other = fake_user!()
      mod = fake_user!()

      {:ok, _} =
        Bonfire.Boundaries.Circles.add_to_circles(
          mod,
          Bonfire.Boundaries.Scaffold.Instance.mod_circle(),
          skip_boundary_check: true
        )

      conn = post_event(conn, user, username, [%{"type" => "Category", "name" => "Poetry"}])

      assert [topic] = conn |> posted_activity() |> tagged_categories()

      assert Bonfire.Boundaries.can?(user, :tag, topic)
      assert Bonfire.Boundaries.can?(other, :follow, topic)
      refute Bonfire.Boundaries.can?(other, :tag, topic)

      # the instance's moderators administer a topic that nobody set up by hand
      assert Bonfire.Boundaries.can?(mod, :mediate, topic)
      assert Bonfire.Boundaries.can?(mod, :edit, topic)
      refute Bonfire.Boundaries.can?(other, :mediate, topic)
    end

    test "is in the feed of the topic it made from its Category tag",
         %{conn: conn, user: user, username: username} do
      conn = post_event(conn, user, username, [%{"type" => "Category", "name" => "Poetry"}])

      activity = posted_activity(conn)
      assert [topic] = tagged_categories(activity)

      topic = repo().maybe_preload(topic, :character)

      feed =
        Bonfire.Social.FeedLoader.feed(%{feed_ids: [topic.character.outbox_id]},
          current_user: user
        )

      assert Bonfire.Social.FeedLoader.feed_contains?(feed, activity, current_user: user)
    end

    test "is in the feed of the topic its Category tag names, when the poster may tag the topic",
         %{conn: conn, user: user, username: username} do
      topic =
        fake_category!(user, nil, %{type: :topic, name: "Jazz"})
        |> repo().maybe_preload(:character)

      iri = Bonfire.Me.Characters.character_url(topic)

      conn =
        post_event(conn, user, username, [%{"type" => "Category", "id" => iri, "name" => "Jazz"}])

      assert conn.status == 201
      activity = posted_activity(conn)

      feed =
        Bonfire.Social.FeedLoader.feed(%{feed_ids: [topic.character.outbox_id]},
          current_user: user
        )

      assert Bonfire.Social.FeedLoader.feed_contains?(feed, activity, current_user: user)
    end

    test "is tagged but not in the feed of a topic the poster may not tag",
         %{conn: conn, user: user, username: username} do
      owner = fake_user!()

      topic =
        fake_category!(owner, nil, %{type: :topic, name: "Jazz"})
        |> repo().maybe_preload(:character)

      iri = Bonfire.Me.Characters.character_url(topic)

      # the precondition, so that what is refused below is the `:tag` permission and not something else
      refute Bonfire.Boundaries.can?(user, :tag, topic)

      conn =
        post_event(conn, user, username, [%{"type" => "Category", "id" => iri, "name" => "Jazz"}])

      assert conn.status == 201
      activity = posted_activity(conn)

      assert topic.id in Enum.map(activity.tags, & &1.id)

      feed =
        Bonfire.Social.FeedLoader.feed(%{feed_ids: [topic.character.outbox_id]},
          current_user: owner
        )

      refute Bonfire.Social.FeedLoader.feed_contains?(feed, activity, current_user: owner)
    end

    test "tags the existing local topic, and creates none, when the name matches one named by its id",
         %{conn: conn, user: user, username: username} do
      topic = fake_category!(user, nil, %{type: :topic, name: "Jazz"})
      iri = Bonfire.Me.Characters.character_url(topic)

      conn =
        post_event(conn, user, username, [%{"type" => "Category", "id" => iri, "name" => "Jazz"}])

      assert conn.status == 201

      assert [%{id: id}] = conn |> posted_activity() |> tagged_categories()
      assert id == topic.id
    end
  end
end
