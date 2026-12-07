defmodule Bonfire.Federate.ActivityPub.ThreadiverseInteropTest do
  @moduledoc """
  Interop pass for the FEP-1b12 threadiverse: Lemmy, PieFed and NodeBB.

  All fixtures are REAL captures from public outboxes (2026-08-26), with every instance hostname rewritten to a `.local` stand-in so nothing here names a real instance or invites a test to reach one. Shapes, paths and ids are otherwise untouched. Provenance for re-capture lives in the group federation plan.

  **They share one wire shape, which is why this is one module rather than three.** Every item across all three outboxes is `Announce{Create{<object>}}` with `audience` set to the community, differing only in the inner object type (`Page` for Lemmy/PieFed, `Article`/`Note` for NodeBB).
  That makes our inbound gap a single fix rather than one per implementor.

  The opposite pole is the mention-triggered bot-group family (`fedigroups_interop_test.exs`):

  | | FediGroups | threadiverse |
  |---|---|---|
  | `Announce.object` | bare id string | embedded `Create` activity |
  | group addressed via | `cc` + `Mention` tag | community in `to` AND `audience` |
  | thread starter | untitled `Note` | `Page` (Lemmy/PieFed) or `Article` (NodeBB) with `name` |

  ⚠️ Mbin has an actor and an `Accept` here but no announce: the instances we tried return HTTP 500 to an unauthenticated actor fetch and serve an EMPTY outbox to a signed one, so an Mbin announce can only be captured by following a magazine and receiving a delivery.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  import Tesla.Mock
  import Bonfire.Federate.ActivityPub.Test.ThreadiverseFixtures

  alias Bonfire.Federate.ActivityPub.Adapter
  alias Bonfire.Federate.ActivityPub.AdapterUtils

  @implementors [
    # `titled` names the fixture used for title assertions. It matters that this is a TEXT post: a
    # Lemmy link post is a `Page` with an `attachment` and no `content`, which is genuinely media
    # rather than a titled post, so asserting a title on one would be testing the wrong thing.
    %{
      name: "Lemmy",
      dir: "lemmy",
      id: "https://lemmy.local/c/technology",
      actor: "community_actor.json",
      announces: ["announce_create_page.json", "announce_create_page_text.json"],
      titled: "announce_create_page_text.json"
    },
    # A second Lemmy community, because image posts are what it's for and `c/technology` has none: all 50 items in its outbox were links. Same software, so it adds no wire shape of its own, but it does carry the third payload kind (see the per-kind tests below).
    %{
      name: "Lemmy (image posts)",
      dir: "lemmy",
      id: "https://lemmy2.local/c/pics",
      actor: "community_actor_pics.json",
      announces: ["announce_create_page_image.json"],
      # an image post becomes Media rather than a titled post, so its title assertion lives in the per-kind tests below, against `metadata.json_ld` instead of `post_content`
      titled: nil
    },
    %{
      name: "PieFed",
      dir: "piefed",
      id: "https://piefed.local/c/piefed_meta",
      actor: "community_actor.json",
      announces: ["announce_create_page.json"],
      titled: "announce_create_page.json"
    },
    %{
      name: "NodeBB",
      dir: "nodebb",
      id: "https://nodebb.local/category/6",
      actor: "category_actor.json",
      announces: ["announce_create_article.json", "announce_create_note.json"],
      titled: "announce_create_article.json"
    },
    # ⚠️ No announce fixture: Mbin serves an EMPTY outbox (`{}`, HTTP 200) even to a SIGNED fetch of
    # a magazine local to the instance, so the outbox-capture technique that worked for the other
    # four yields nothing. An Mbin announce can only be captured by actually following the magazine
    # and receiving a delivery. Actor captured via a signed fetch from a public Bonfire instance.
    %{
      name: "Mbin",
      dir: "mbin",
      id: "https://mbin.local/m/testing",
      actor: "magazine_actor.json",
      announces: [],
      titled: nil
    },
    # Mbin announces only a REMOTE author's post, and not to the author's own instance (`AnnounceHandler` drops every inbox on the post's host), so this one is a Friendica member's `Article` posted into a magazine and announced to a third instance, captured on 2026-10-20 from `fedia.io/m/foo_test`. A local member's post is not announced at all but delivered as the author's own `Create` (`mbin_local_author_test` below).
    %{
      name: "Mbin (a remote author's post)",
      dir: "mbin",
      id: "https://mbin.local/m/foo_test",
      actor: "magazine_actor_foo_test.json",
      announces: ["announce_create_article.json"],
      titled: "announce_create_article.json"
    }
  ]

  defp with_announces, do: Enum.filter(@implementors, &(&1.announces != []))

  # `titled: nil` means this implementor's fixture doesn't become a titled post at all (a Lemmy image
  # post becomes Media, whose title lives in `metadata.json_ld` — asserted in the per-kind tests)
  defp with_titled, do: Enum.filter(@implementors, &(&1.titled not in [nil, []]))

  setup do
    mock(fn
      %{method: :get, url: url} ->
        case served()[url] do
          nil -> %Tesla.Env{status: 404, body: ""}
          body -> json(body)
        end

      # outgoing deliveries (eg. the Follow in the handshake test) go nowhere, but must not raise
      %{method: :post} ->
        %Tesla.Env{status: 202, body: ""}
    end)

    :ok
  end

  describe "the community actor" do
    test "becomes a local group, with no rewrite allowlist needed" do
      for %{name: name, id: community} <- @implementors do
        assert {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => community})

        assert %Bonfire.Classify.Category{type: :group} = group,
               "#{name}: a `Group` actor says what it is, so it should need no rewrite"
      end
    end

    # A mirror without the community's own name and description is not browsable: people would be
    # asked to join "piefed_meta" with no idea what it is. All five captures carry both fields.
    test "keeps the community's name and description, so the mirror is browsable" do
      for %{name: name, id: community, dir: dir, actor: actor_file} <- @implementors do
        actor = fixture(dir, actor_file)

        assert actor["name"] && actor["summary"], "#{name}: fixture should carry both"

        assert {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => community})
        group = repo().maybe_preload(group, :profile)

        assert e(group, :profile, :name, nil) == actor["name"],
               "#{name}: a mirrored community should carry its own name"

        # its text, as its HTML is cleaned up when stored, as a remote user's bio is
        assert Bonfire.Common.Text.text_only(e(group, :profile, :summary, nil)) ==
                 Bonfire.Common.Text.text_only(actor["summary"]),
               "#{name}: and its own description"
      end
    end

    # A community can also reach us as the OBJECT of an activity rather than as an actor we went and
    # fetched. It is the same community either way, so it has to arrive with the same fields: this
    # path used to store the raw AS2 map and produce a group with no name, summary or policy.
    test "arrives complete when it comes as an activity's object rather than as an actor" do
      %{id: community, dir: dir, actor: actor_file} =
        Enum.find(@implementors, &(&1.name == "PieFed"))

      actor = fixture(dir, actor_file)

      assert {:ok, group} =
               Bonfire.Classify.Categories.ap_receive_activity(
                 nil,
                 %{data: %{"type" => "Create"}},
                 %{data: actor}
               )

      group = repo().maybe_preload(group, [:profile, character: [:peered]])

      assert e(group, :profile, :name, nil) == actor["name"],
             "a community named in an activity is still that community, with its own name"

      assert {:ok, fetched} = Adapter.maybe_create_remote_actor(%{"id" => community})

      assert fetched.id == group.id,
             "and it should be the SAME mirror we would have created by fetching the actor"
    end

    # `attributedTo` is how this family says who moderates, and it decides whether we can validate
    # their moderation as mod-listed rather than only same-origin. Membership of that circle carries
    # the `:moderate` grant, which is deliberate: see the decision in the group federation plan.
    test "the community's moderators become the mirrored group's moderators" do
      for %{name: name, id: community, dir: dir, actor: actor_file} <- @implementors do
        moderators = fixture(dir, actor_file)["attributedTo"]

        assert {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => community})

        # the moderators collection is read by a queued job, not while the mirror is made
        Oban.drain_queue(queue: :remote_fetcher, with_recursion: true)

        assert Bonfire.Classify.Categories.moderators(group) != [],
               "#{name}: declares moderators at #{inspect(moderators)}, so the mirrored group should have some"
      end
    end

    # A community's own declarations change: moderators come and go, and it can start restricting
    # posting or requiring approval. Applying them only at creation would leave the mirror asserting
    # whatever it declared the day we first saw it. Lemmy re-syncs moderators on every fetch.
    test "a community's later changes are picked up, not just its first state" do
      %{id: community, dir: dir, actor: actor_file} =
        Enum.find(@implementors, &(&1.name == "Lemmy"))

      assert {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => community})

      refute Bonfire.Boundaries.Presets.group_dimension_slugs(group)[:participation] ==
               "moderators",
             "the captured actor has `postingRestrictedToMods: false`"

      restricted =
        fixture(dir, actor_file)
        |> Map.put("postingRestrictedToMods", true)

      Bonfire.Federate.ActivityPub.Adapter.update_remote_actor(group, restricted)

      {:ok, reloaded} = Bonfire.Classify.Categories.get(id(group), skip_boundary_check: true)

      assert Bonfire.Boundaries.Presets.group_dimension_slugs(reloaded)[:participation] ==
               "moderators",
             "a community that starts restricting posting to moderators should restrict it here too"
    end

    # Joining a threadiverse community IS a Follow, answered with an `Accept` carrying the original Follow embedded rather than referenced by id. The fixture is a real Mbin `Accept` of a Follow our dev instance sent, and the four NodeBB Accepts we captured are the same shape, so one covers the handshake for both.
    test "the community's Accept of our Follow is understood" do
      follower = fake_user!()
      {:ok, follower_actor} = ActivityPub.Actor.get_cached(pointer: follower)

      %{id: community} = Enum.find(@implementors, &(&1.name == "Mbin"))
      {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => community})

      # a follow of a remote actor stays a request until they answer, which is the state the Accept
      # is supposed to resolve
      assert {:ok, request} = Bonfire.Social.Graph.Follows.follow(follower, group)
      refute Bonfire.Social.Graph.Follows.following?(follower, group)

      follow_activity = Bonfire.Federate.ActivityPub.Outgoing.ap_activity!(request)

      # bind the captured Accept to this run's Follow, keeping Mbin's own fields (its `f/object` id,
      # the kbin `@context`, and the `state: "pending"` it adds to the embedded Follow)
      accept =
        fixture("mbin", "accept_follow.json")
        |> put_in(["object", "id"], follow_activity.data["id"])
        |> put_in(["object", "actor"], follower_actor.ap_id)

      assert {:ok, _} = ActivityPub.Federator.Transformer.handle_incoming(accept)

      assert Bonfire.Social.Graph.Follows.following?(follower, group),
             "an Accept of our Follow should leave us following the community"
    end

    # the Join button sends a `Follow` and a `Join`, and Mbin answers only the `Follow`, so its `Accept` is what has to settle the join request too. Both captured shapes: the older one, and Mbin 1.11's, which embeds our Follow with its FEP-8b32 proof (stripped from the fixture, as the host rewrite breaks it) and addresses it to the magazine alone, captured from a live run of the same Join (`group_interop_live_test.exs`)
    test "after the Join button, the community's Accept of our Follow makes us a member" do
      %{id: community} = Enum.find(@implementors, &(&1.name == "Mbin"))
      {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => community})

      join_verb_id = Bonfire.Boundaries.Verbs.get_id!(:join)

      for accept_file <- ["accept_follow.json", "accept_follow_after_join.json"] do
        follower = fake_user!()
        {:ok, follower_actor} = ActivityPub.Actor.get_cached(pointer: follower)

        # an open magazine is asked too, and both the Join and the Follow sent alongside wait for Mbin's answer to the Follow
        assert {:ok, %{member: false, requested: true}} =
                 Bonfire.Classify.Categories.join_and_follow_group(follower, group)

        refute Bonfire.Classify.Categories.member?(follower, group),
               "#{accept_file}: the magazine has not agreed yet"

        assert Bonfire.Social.Requests.requested?(follower, Bonfire.Data.Social.Follow, group)

        # what Mbin answers is the Follow we sent it, as the AP store has it
        assert %{data: %{"id" => _}} =
                 follow_activity =
                 ActivityPub.Object.fetch_latest_activity(
                   follower_actor.ap_id,
                   community,
                   "Follow"
                 ),
               "the Join button should send the magazine a Follow, which is the only thing Mbin answers"

        # bound to this run's Follow and to the magazine it was sent to (the newer capture is from another magazine)
        accept =
          fixture("mbin", accept_file)
          |> Map.put("actor", community)
          |> put_in(["object", "id"], follow_activity.data["id"])
          |> put_in(["object", "actor"], follower_actor.ap_id)
          |> put_in(["object", "object"], community)

        assert {:ok, _} = ActivityPub.Federator.Transformer.handle_incoming(accept)

        assert Bonfire.Classify.Categories.member?(follower, group),
               "#{accept_file}: Mbin's Accept of our Follow should make us a member"

        assert Bonfire.Social.Graph.Follows.following?(follower, group), accept_file

        refute Bonfire.Social.Requests.requested?(follower, Bonfire.Data.Social.Follow, group),
               "#{accept_file}: and leave no follow request waiting"

        refute Bonfire.Social.Requests.requested?(follower, join_verb_id, group),
               "#{accept_file}: nor a join request"
      end
    end

    # a community that approves its followers is mirrored as reviewing joins, so Join leaves a join request waiting, and software that never answers the `Join` settles it only through its `Accept` of the Follow. Mbin's magazines don't declare `manuallyApprovesFollowers` (its `GroupFactory` leaves it out), so this is a mirror made some other way, or a community of software that does declare it, answering as Mbin does
    test "after the Join button on a community that approves followers, its Accept makes us a member" do
      follower = fake_user!()
      {:ok, follower_actor} = ActivityPub.Actor.get_cached(pointer: follower)

      %{id: community, dir: dir, actor: actor_file} =
        Enum.find(@implementors, &(&1.name == "Mbin"))

      {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => community})

      Adapter.update_remote_actor(
        group,
        fixture(dir, actor_file)
        |> Map.put("manuallyApprovesFollowers", true)
        # as storing an incoming actor does
        |> ActivityPub.Federator.Transformer.fix_openness()
      )

      {:ok, group} = Bonfire.Classify.Categories.get(id(group), skip_boundary_check: true)

      # the positive first: the mirror reviews joins, which is the case this is about
      assert Bonfire.Boundaries.Presets.group_dimension_slugs(group)[:membership] == "on_request"

      join_verb_id = Bonfire.Boundaries.Verbs.get_id!(:join)

      assert {:ok, %{requested: true} = answer} =
               Bonfire.Classify.Categories.join_and_follow_group(follower, group)

      refute answer[:member]
      assert Bonfire.Social.Requests.requested?(follower, join_verb_id, group)
      assert Bonfire.Social.Requests.requested?(follower, Bonfire.Data.Social.Follow, group)

      assert %{data: %{"id" => _}} =
               follow_activity =
               ActivityPub.Object.fetch_latest_activity(follower_actor.ap_id, community, "Follow")

      accept =
        fixture("mbin", "accept_follow.json")
        |> put_in(["object", "id"], follow_activity.data["id"])
        |> put_in(["object", "actor"], follower_actor.ap_id)

      assert {:ok, _} = ActivityPub.Federator.Transformer.handle_incoming(accept)

      assert Bonfire.Social.Graph.Follows.following?(follower, group)

      assert Bonfire.Classify.Categories.member?(follower, group),
             "Mbin's Accept of our Follow should settle the join request too"

      refute Bonfire.Social.Requests.requested?(follower, join_verb_id, group),
             "and leave no join request waiting"
    end
  end

  describe "the announced post" do
    test "is ingested and lands in the community's feed" do
      for %{name: name, dir: dir, id: community, announces: [announce_file | _]} <-
            with_announces() do
        announce = fixture(dir, announce_file)
        object = announce["object"]["object"]

        receive_announce(announce)

        group = AdapterUtils.get_character_by_ap_id!(community)
        post = announced_post!(name, object["id"])

        assert Bonfire.Social.FeedLoader.feed_contains?(:user_activities, post,
                 by: group,
                 current_user: group
               ),
               "#{name}: the announced #{object["type"]} should land in the community's feed"

        # the feed the group's page shows is its outbox, which the check above, by who acted, doesn't look at
        {:ok, group} = Bonfire.Classify.Categories.get(id(group), skip_boundary_check: true)
        group = Bonfire.Common.Repo.maybe_preload(group, :character)

        assert Bonfire.Social.FeedLoader.feed_contains?(:recent_discussions, post,
                 feed_ids: Bonfire.Classify.Categories.group_feed_ids(group),
                 current_user: fake_user!()
               ),
               "#{name}: the announced #{object["type"]} should be on the community's page"
      end
    end

    # the "All known groups" feed takes every group's outbox, a mirror's included, so the community's boost is what brings the post in, as on its page
    test "is in All known groups, through the community's boost" do
      for %{name: name, dir: dir, id: community, announces: [announce_file | _]} <-
            with_announces() do
        announce = fixture(dir, announce_file)
        object = announce["object"]["object"]

        receive_announce(announce)

        post = announced_post!(name, object["id"])

        assert Bonfire.Social.FeedLoader.feed_contains?(:known_groups, post,
                 current_user: fake_user!()
               ),
               "#{name}: the announced #{object["type"]} should be in All known groups (#{community})"
      end
    end

    # the /groups origin menu narrows the feed by where each group is hosted, so a mirror's posts are from other instances
    test "is in All known groups from other instances, not from this instance" do
      for %{name: name, dir: dir, id: community, announces: [announce_file | _]} <-
            with_announces() do
        announce = fixture(dir, announce_file)
        object = announce["object"]["object"]

        receive_announce(announce)

        post = announced_post!(name, object["id"])
        reader = fake_user!()

        assert Bonfire.Social.FeedLoader.feed_contains?(:known_groups, post,
                 current_user: reader,
                 feed_filters: %{in_groups: [:all, :remote]}
               ),
               "#{name}: the announced #{object["type"]} should be in the mirrors' feed (#{community})"

        refute Bonfire.Social.FeedLoader.feed_contains?(:known_groups, post,
                 current_user: reader,
                 feed_filters: %{in_groups: [:all, :local]}
               ),
               "#{name}: the announced #{object["type"]} should not be in this instance's groups' feed"
      end
    end

    test "is in My groups once I joined the community" do
      for %{name: name, dir: dir, id: community, announces: [announce_file | _]} <-
            with_announces() do
        announce = fixture(dir, announce_file)
        object = announce["object"]["object"]

        receive_announce(announce)

        group = AdapterUtils.get_character_by_ap_id!(community)
        post = announced_post!(name, object["id"])
        member = fake_user!()

        refute Bonfire.Social.FeedLoader.feed_contains?(:my_groups, post, current_user: member),
               "#{name}: control: not in My groups before joining"

        assert {:ok, _} = Bonfire.Classify.Categories.join_group(member, group)

        refute Bonfire.Classify.Categories.member?(member, group),
               "#{name}: the community has not agreed yet"

        # the community admits them when it answers, applied here as its Accept applies it
        assert {:ok, _} =
                 Bonfire.Classify.Categories.join_group(member, group,
                   skip_boundary_check: true,
                   incoming: true
                 )

        assert Bonfire.Classify.Categories.member?(member, group),
               "#{name}: control: the community's answer made a member, not a requester"

        assert Bonfire.Social.FeedLoader.feed_contains?(:my_groups, post, current_user: member),
               "#{name}: the announced #{object["type"]} should be in My groups once joined"
      end
    end

    # Mbin delivers a comment's `Create` straight to the server of the thread's author, and the magazine's `Announce` of that same `Create` to its followers, so where the thread was started here both reach us, the `Create` first. The `Announce` still has to make the community's boost of it
    test "is on the community's page when its Create arrived before the community's Announce" do
      %{id: community, dir: dir, announces: [announce_file | _]} =
        Enum.find(@implementors, &(&1.name == "Mbin (a remote author's post)"))

      announce = fixture(dir, announce_file)
      object = announce["object"]["object"]

      # the author's own delivery, before the community relays it
      receive_announce(announce["object"])
      post = announced_post!("Mbin", object["id"])
      group = AdapterUtils.get_character_by_ap_id!(community)

      # the positive first: the post is here, and not yet the community's
      refute Bonfire.Social.Boosts.boosted?(group, post)

      receive_announce(announce)

      assert Bonfire.Social.Boosts.boosted?(group, post),
             "the community's Announce of a Create we already hold should still be its boost"

      {:ok, group} = Bonfire.Classify.Categories.get(id(group), skip_boundary_check: true)
      group = repo().maybe_preload(group, :character)

      assert Bonfire.Social.FeedLoader.feed_contains?(:recent_discussions, post,
               feed_ids: Bonfire.Classify.Categories.group_feed_ids(group),
               current_user: fake_user!()
             )
    end

    test "keeps its title and original author" do
      for %{name: name, dir: dir, titled: announce_file} <- with_titled() do
        announce = fixture(dir, announce_file)
        object = announce["object"]["object"]

        receive_announce(announce)
        post = announced_post!(name, object["id"])

        assert e(post, :post_content, :name, nil) == object["name"],
               "#{name}: `name` is a real title on these thread starters and must survive ingest"

        assert URIs.canonical_url(e(post, :created, :creator, nil)) == object["attributedTo"],
               "#{name}: attribution belongs to the author, not the announcing community"
      end
    end
  end

  # A community announces a post to its followers, and our copy of the community shows it once that `Announce` arrives. Mbin sends it to every follower but the server the post came from (`AnnounceHandler.php`, its inbox filter), so a post made here would never reach our copy's feed that way
  describe "a post made here into a community hosted elsewhere" do
    # what the community's server says it runs, as its nodeinfo would, on top of the captured actors the setup serves, and any `also_served` `%{url => body}`
    defp serve_nodeinfo(host, software_name, also_served \\ %{}) do
      # what an earlier test learned about the same made-up host must not answer for this one
      ActivityPub.Instances.delete_host_cache(host, :software)
      served = Map.merge(served(), also_served)

      mock(fn
        %{method: :get, url: "https://" <> _ = url} = env ->
          cond do
            url == "https://#{host}/.well-known/nodeinfo" ->
              json(%{
                "links" => [
                  %{
                    "rel" => "http://nodeinfo.diaspora.software/ns/schema/2.0",
                    "href" => "https://#{host}/nodeinfo/2.0"
                  }
                ]
              })

            url == "https://#{host}/nodeinfo/2.0" ->
              struct(env,
                status: 200,
                body: Jason.encode!(%{"software" => %{"name" => software_name}})
              )

            body = served[url] ->
              json(body)

            true ->
              %Tesla.Env{status: 404, body: ""}
          end

        %{method: :post} ->
          %Tesla.Env{status: 202, body: ""}
      end)
    end

    defp on_the_community_page?(group, post) do
      {:ok, group} = Bonfire.Classify.Categories.get(id(group), skip_boundary_check: true)
      group = repo().maybe_preload(group, :character)

      Bonfire.Social.FeedLoader.feed_contains?(:recent_discussions, post,
        feed_ids: Bonfire.Classify.Categories.group_feed_ids(group),
        current_user: fake_user!()
      )
    end

    test "on Mbin, shows on our copy of the community's page, though its Announce never comes back" do
      serve_nodeinfo("mbin.local", "mbin")
      %{id: community} = Enum.find(@implementors, &(&1.name == "Mbin"))
      {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => community})

      post =
        Bonfire.Classify.Simulate.fake_post_in_group!(fake_user!(), group, "<p>from here</p>")

      # the positive first: the post went into the community, which is what puts it on the page
      assert {:ok, _, in_group} = Bonfire.Classify.Categories.group_of_object(post)
      assert id(in_group) == id(group)

      assert on_the_community_page?(group, post),
             "a post made here into an Mbin magazine should be on our copy of its page"

      refute Bonfire.Social.Boosts.boosted?(group, post),
             "nothing should be done in the community's name: it never boosted the post"
    end

    test "on Lemmy, waits for the community's Announce as before" do
      serve_nodeinfo("lemmy.local", "lemmy")
      %{id: community} = Enum.find(@implementors, &(&1.name == "Lemmy"))
      {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => community})

      post =
        Bonfire.Classify.Simulate.fake_post_in_group!(fake_user!(), group, "<p>from here</p>")

      assert {:ok, _, in_group} = Bonfire.Classify.Categories.group_of_object(post)
      assert id(in_group) == id(group)

      refute on_the_community_page?(group, post),
             "Lemmy announces a post back to the server it came from, so that Announce is what puts it on the page"
    end
  end

  # Mbin never announces what a user of the magazine's own server writes in it: the author's `Create` goes straight to the magazine's subscribers (`Outbox/CreateHandler.php`), and the magazine announces only what arrived from another server (`Inbox/CreateHandler.php`). So that `Create` is all we ever get, and it has to put the post on our copy of the magazine's page
  describe "content written on the community's own server" do
    @mbin_magazine "https://mbin.local/m/foo_test"

    # the captured `Create` with its own ids, so each test's post is a new one to us
    defp mbin_create_variant(create, suffix) do
      create
      |> Map.update!("id", &"#{&1}/#{suffix}")
      |> update_in(["object", "id"], &"#{&1}/#{suffix}")
    end

    # the same `Create` written by someone on another server, as Mbin would deliver it to us had we followed them
    defp by_author_elsewhere(create, author) do
      host = URI.parse(author).host

      create
      |> Map.merge(%{
        "actor" => author,
        "id" => "https://#{host}/activities/#{System.unique_integer([:positive])}"
      })
      |> update_in(["object"], fn object ->
        Map.merge(object, %{
          "attributedTo" => author,
          "id" => "https://#{host}/objects/#{System.unique_integer([:positive])}"
        })
      end)
    end

    defp receive_in_magazine(create, software) do
      serve_nodeinfo("mbin.local", software, %{create["actor"] => author_actor(create["actor"])})
      {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => @mbin_magazine})

      receive_announce(create)
      {group, announced_post!("Mbin", create["object"]["id"])}
    end

    test "on Mbin, a thread by one of its users is on our copy of the community's page" do
      create =
        fixture("mbin", "create_page_by_local_author.json") |> mbin_create_variant("own_thread")

      {group, post} = receive_in_magazine(create, "mbin")

      assert on_the_community_page?(group, post),
             "Mbin never announces its own users' threads, so their Create has to put them on the page"

      refute Bonfire.Social.Boosts.boosted?(group, post),
             "nothing should be done in the community's name: it never boosted the post"
    end

    test "on Mbin, a microblog post by one of its users is on our copy of the community's page" do
      create =
        fixture("mbin", "create_note_by_local_author.json")
        |> mbin_create_variant("own_microblog")
        |> update_in(["object"], &Map.delete(&1, "inReplyTo"))

      {group, post} = receive_in_magazine(create, "mbin")

      assert on_the_community_page?(group, post)
      refute Bonfire.Social.Boosts.boosted?(group, post)
    end

    test "on Mbin, a comment by one of its users is in its thread on our copy of the community's page" do
      thread_create =
        fixture("mbin", "create_page_by_local_author.json")
        |> mbin_create_variant("commented_thread")

      {group, thread} = receive_in_magazine(thread_create, "mbin")

      comment_create =
        fixture("mbin", "create_note_by_local_author.json")
        |> mbin_create_variant("comment")
        |> put_in(["object", "inReplyTo"], thread_create["object"]["id"])

      receive_announce(comment_create)
      comment = announced_post!("Mbin", comment_create["object"]["id"])

      # the positive first: the comment arrived as a reply in that thread
      assert e(comment, :replied, :thread_id, nil) == id(thread)

      assert on_the_community_page?(group, comment),
             "a comment by one of Mbin's own users is not announced either, so its Create has to put it in the thread on the page"

      refute Bonfire.Social.Boosts.boosted?(group, comment)
    end

    test "on Lemmy, the same Create waits for the community's Announce" do
      create =
        fixture("mbin", "create_page_by_local_author.json") |> mbin_create_variant("on_lemmy")

      {group, post} = receive_in_magazine(create, "lemmy")

      refute on_the_community_page?(group, post),
             "Lemmy announces its own users' posts, so that Announce is what puts them on the page"
    end

    test "on Mbin, a Create by someone on another server waits for the community's Announce" do
      create =
        fixture("mbin", "create_page_by_local_author.json")
        |> by_author_elsewhere("https://friendica.local/profile/someone")

      {group, post} = receive_in_magazine(create, "mbin")

      refute on_the_community_page?(group, post),
             "Mbin announces a post from another server, so that Announce is what puts it on the page"
    end
  end

  # `commentsEnabled` is how this family states a thread's reply status ON THE POST, where `Lock` states a change to it. Both mean the same thing locally, so both end in the same `:lock` block: this is the case of a thread that was already closed when we first saw it, which is what a backfill or a first fetch of an old thread looks like.
  # Mbin gives each thread a `summary` of its shortened title and its #tags, for software that shows `summary` but not `name` (`EntryPageFactory.php`). Shown here under the title, it only says the title twice, so a summary that is just the title, or just the start of the body, cut short and followed by hashtags, is dropped; a summary that says something else is kept
  describe "a summary that only repeats the post" do
    defp receive_create_by_mbin_author(create) do
      author = create["actor"]
      served = served()

      mock(fn
        %{method: :get, url: ^author} ->
          json(author_actor(author))

        %{method: :get, url: url} ->
          if body = served[url], do: json(body), else: %Tesla.Env{status: 404, body: ""}

        %{method: :post} ->
          %Tesla.Env{status: 202, body: ""}
      end)

      receive_announce(create)
      announced_post!("Mbin", create["object"]["id"])
    end

    test "is dropped when it is the title cut short, followed by hashtags" do
      create = fixture("mbin", "create_page_by_local_author.json")
      # the positive first: the capture carries the shape this is about
      assert create["object"]["summary"] =~ "..."
      assert create["object"]["summary"] =~ "#foo_test"

      post = receive_create_by_mbin_author(create)

      assert e(post, :post_content, :name, nil) == create["object"]["name"]
      assert e(post, :post_content, :summary, nil) in [nil, ""]
    end

    test "is dropped when it is the start of the body, cut short, followed by hashtags" do
      create =
        fixture("mbin", "create_page_by_local_author.json")
        |> update_in(["object"], fn object ->
          object
          |> Map.delete("name")
          |> Map.put("summary", "A collective claiming data as a tool… #foo_test")
          |> Map.put("id", object["id"] <> "/untitled")
        end)
        |> Map.update!("id", &(&1 <> "/untitled"))

      post = receive_create_by_mbin_author(create)

      # the positive first: the body arrived
      assert e(post, :post_content, :html_body, nil) =~ "A collective claiming data"
      assert e(post, :post_content, :summary, nil) in [nil, ""]
    end

    test "is kept when it says something the title and body don't" do
      create =
        fixture("mbin", "create_page_by_local_author.json")
        |> update_in(["object"], fn object ->
          object
          |> Map.put("summary", "Content warning: talk of surveillance")
          |> Map.put("id", object["id"] <> "/warned")
        end)
        |> Map.update!("id", &(&1 <> "/warned"))

      post = receive_create_by_mbin_author(create)

      assert e(post, :post_content, :summary, nil) =~ "Content warning: talk of surveillance"
    end
  end

  describe "a thread closed to replies" do
    test "arrives closed when the post says comments are disabled" do
      someone = fake_user!()
      announce = fixture("piefed", "announce_create_page.json")

      assert announce["object"]["object"]["commentsEnabled"] == true,
             "the capture should start open, or the two halves of this test are the same case"

      # the captured post, unmodified: the control, without which "closed" and "never ingested at
      # all" are the same observation
      receive_announce(announce)
      open = announced_post!("PieFed", announce["object"]["object"]["id"])

      assert Bonfire.Boundaries.can?(someone, :reply, open),
             "a post with comments enabled should be repliable"

      # the same announce with comments disabled. A flipped field rather than a capture, because a
      # community outbox only announces a post as it is CREATED, so an already-closed thread is not
      # something an outbox can hand us
      closed_announce =
        announce
        |> variant_of("closed")
        |> put_in(["object", "object", "commentsEnabled"], false)

      serve_posts_of([closed_announce])
      receive_announce(closed_announce)
      closed = announced_post!("PieFed", closed_announce["object"]["object"]["id"])

      refute Bonfire.Boundaries.can?(someone, :reply, closed),
             "`commentsEnabled: false` closes a thread to replies, exactly as an incoming `Lock` does"
    end

    # A link post becomes `Bonfire.Files.Media` rather than a `Post`, and it is still a thread people
    # reply to, so it has to honour the same field. This is what makes the handling live at the
    # ingest seam instead of in `Bonfire.Posts`: link posts are most of what Lemmy federates, so
    # reading the field only for posts would miss the common case.
    test "including when the post is a link, which becomes Media rather than a Post" do
      someone = fake_user!()

      # the field is not in this capture, since the thread we captured is open. Added rather than
      # captured, because what is under test is our handling of a closed thread that lands as Media,
      # not whether a given capture carries the field
      closed_announce =
        fixture("lemmy", "announce_create_page.json")
        |> variant_of("closed")
        |> put_in(["object", "object", "commentsEnabled"], false)

      serve_posts_of([closed_announce])
      receive_announce(closed_announce)
      closed = announced_post!("Lemmy link", closed_announce["object"]["object"]["id"])

      assert %Bonfire.Files.Media{} = closed,
             "a link post is media, which is the whole point of this case"

      refute Bonfire.Boundaries.can?(someone, :reply, closed),
             "media carries the `replied` mixin, so a closed link thread must close here too"
    end
  end

  # PieFed batches deliveries to receivers it believes can cope, sending ONE `Announce` whose `object` is a LIST of activities. It only does this for `piefed` and `pylova` receivers, so no outbox will ever hand us one and this fixture is CONSTRUCTED from the shape its source emits: a documented exception to "fixtures are real captures", justified because what is under test is our robustness rather than their wire shape.
  # The failure it guards against is silent: a list falls through to the bare-id clause, which does the wrong thing with a whole batch rather than erroring.
  test "a batched Announce ingests every activity in the batch, not just the first" do
    announce = fixture("piefed", "announce_create_page.json")
    second = variant_of(announce, "batched")

    batch = Map.put(announce, "object", [announce["object"], second["object"]])

    serve_posts_of([second])
    receive_announce(batch)

    for {a, which} <- [{announce, "first"}, {second, "second"}] do
      id = a["object"]["object"]["id"]

      assert {:ok, %{pointer_id: pointer_id}} = ActivityPub.Object.get_cached(ap_id: id),
             "the #{which} activity in the batch should have been ingested"

      refute is_nil(pointer_id), "and linked to a local record"
    end
  end

  # NodeBB is the only one of the three whose community outbox carries replies at all — Lemmy and
  # PieFed outboxes list only top-level posts.
  test "NodeBB: an announced reply keeps its inReplyTo" do
    announce = fixture("nodebb", "announce_create_note.json")
    note = announce["object"]["object"]

    assert note["inReplyTo"], "fixture should be a reply"

    receive_announce(announce)
    post = announced_post!("NodeBB", note["id"])

    assert e(post, :replied, :reply_to_id, nil),
           "an announced reply should be threaded locally, not orphaned"
  end

  # NodeBB puts the topic's title as `name` on every reply, so shown under the reply it only says the thread's title again. A reply's `name` is dropped when it is the title of what it replies to (ignoring a leading "Re: "), and kept when it says something else.
  describe "a NodeBB reply's title" do
    defp receive_nodebb_reply(name) do
      topic = fixture("nodebb", "announce_create_article.json")
      receive_announce(topic)

      reply =
        fixture("nodebb", "announce_create_note.json")
        |> put_in(["object", "object", "name"], name)

      # the reply's id is unchanged, so what is served for it has to be the reply as changed here
      reply_id = reply["object"]["object"]["id"]
      reply_object = reply["object"]["object"]
      served = served()

      mock(fn
        %{method: :get, url: ^reply_id} ->
          json(reply_object)

        %{method: :get, url: url} ->
          if body = served[url], do: json(body), else: %Tesla.Env{status: 404, body: ""}

        %{method: :post} ->
          %Tesla.Env{status: 202, body: ""}
      end)

      receive_announce(reply)
      {topic, announced_post!("NodeBB", reply["object"]["object"]["id"])}
    end

    test "is dropped when it repeats the topic's title" do
      topic = fixture("nodebb", "announce_create_article.json")
      note = fixture("nodebb", "announce_create_note.json")["object"]["object"]

      # the positive first: the capture carries the shape this is about
      assert note["inReplyTo"] == topic["object"]["object"]["id"]
      assert note["name"] == topic["object"]["object"]["name"]

      {_, reply} = receive_nodebb_reply(note["name"])

      assert e(reply, :post_content, :html_body, nil), "the reply arrived"
      assert e(reply, :post_content, :name, nil) in [nil, ""]
    end

    test "is dropped when it repeats the topic's title after a leading Re:" do
      title = fixture("nodebb", "announce_create_article.json")["object"]["object"]["name"]

      {_, reply} = receive_nodebb_reply("Re: " <> title)

      assert e(reply, :post_content, :html_body, nil), "the reply arrived"
      assert e(reply, :post_content, :name, nil) in [nil, ""]
    end

    test "is kept when it is a different title" do
      {_, reply} = receive_nodebb_reply("Another title entirely")

      assert e(reply, :post_content, :name, nil) == "Another title entirely"
    end
  end

  # Lemmy gives every thread starter the same `Page` type, so the KIND of post is carried entirely by the payload, and each kind has to be pinned separately — that is what decides whether replies and threading work on it locally. Captured from `lemmy.world/c/technology` and `/c/pics`:
  #
  # | kind  | `content` | `attachment`                                  | `image`            |
  # |-------|-----------|-----------------------------------------------|--------------------|
  # | text  | yes       | `[]`                                          | no                 |
  # | link  | optional  | `[{type: "Link", href, mediaType: text/html}]` | Lemmy-hosted thumb |
  # | image | yes       | `[{type: "Image", url}]` — `url`, NOT `href`   | Lemmy-hosted thumb |
  #
  # `image` is always Lemmy's own re-hosted copy, never the source: for a link post it thumbnails the article's preview image, for an image post it thumbnails the attached image itself.
  describe "each kind of Lemmy payload" do
    test "a text thread starter becomes a post you can reply to" do
      text = fixture("lemmy", "announce_create_page_text.json")
      receive_announce(text)

      obj = announced_post!("Lemmy text", text["object"]["object"]["id"])

      assert e(obj, :post_content, :html_body, nil),
             "a self-post has a body, so it should be a post you can reply to, not an attachment"
    end

    test "a link thread starter becomes media, keeping its title" do
      link = fixture("lemmy", "announce_create_page.json")
      object = link["object"]["object"]

      assert object["name"], "fixture should carry a title"

      receive_announce(link)
      obj = announced_post!("Lemmy link", object["id"])

      assert %Bonfire.Files.Media{} = obj,
             "a link post is genuinely media: a title plus a URL"

      json = e(obj, :metadata, "json_ld", nil) || e(obj, :metadata, :json_ld, nil)

      assert json["name"] == object["name"],
             "a link post is titled too, so the title has to survive into the media metadata"
    end

    # An image post also becomes Media, but unlike a bare link it carries a title AND a body that people actually read. Media keeps those in `metadata.json_ld`, so what matters is that they SURVIVE ingest and stay available to whatever renders the media preview, losing them here would be losing the post's actual content, not just a caption.
    test "an image thread starter keeps its title and body in its media metadata" do
      image = fixture("lemmy", "announce_create_page_image.json")
      object = image["object"]["object"]

      assert object["attachment"] |> List.first() |> Map.get("type") == "Image",
             "fixture should be an image post"

      assert object["name"] && object["content"],
             "fixture should carry both a title and a body"

      receive_announce(image)
      obj = announced_post!("Lemmy image", object["id"])

      assert %Bonfire.Files.Media{} = obj

      json = e(obj, :metadata, "json_ld", nil) || e(obj, :metadata, :json_ld, nil)

      assert json, "the announced object should be kept as media metadata, not discarded"

      assert json["name"] == object["name"],
             "an image post has a real title and it has to reach the preview component"

      assert json["content"] == object["content"],
             "an image post's body is its content, so it must survive ingest"

      # preserving it isn't enough on its own: `MediaLinkLive` renders the title via
      # `Media.media_label/1` and the body via `Media.description/1`, so both have to resolve or the
      # post's text is stored but invisible
      assert Bonfire.Files.Media.media_label(obj) == object["name"],
             "the title has to reach the media preview component"

      assert Bonfire.Files.Media.description(obj) == object["content"],
             "the body has to reach the media preview component"
    end
  end

  # A relay is an obvious way to launder blocked content: if unwrapping bypassed MRF, any blocked instance could still reach us by getting a group to announce its posts. MRF runs inside `Object.insert/4`, which the unwrapped inner activity goes through like any other Create, so it should be filtered, asserted rather than assumed.
  test "a blocked author's instance cannot reach us via a group relay" do
    %{dir: dir, titled: titled} = Enum.find(@implementors, &(&1.name == "Lemmy"))
    announce = fixture(dir, titled)
    object = announce["object"]["object"]
    author_host = URI.parse(object["attributedTo"]).host

    # `ActivityPub.Config`, which is where the MRF policies read boundaries from
    original = ActivityPub.Config.get(:boundaries, [])
    ActivityPub.Config.put(:boundaries, block: [author_host], silence_them: [], ghost_them: [])

    try do
      receive_announce(announce)

      assert {:error, :not_found} = ActivityPub.Object.get_cached(ap_id: object["id"]),
             "a relayed post from a blocked instance must not be ingested"
    after
      ActivityPub.Config.put(:boundaries, original)
    end
  end

  # Boundaries derived from what the community declares (`Categories.create_remote/2`). Both flags
  # occur in the wild: announcement-style communities really do set `postingRestrictedToMods: true`, but
  # since each is a single boolean, flipping it on a real captured actor covers the permutations
  # without four more fixture files.
  test "every permutation of the declared flags maps to the right boundaries" do
    for {name, _overrides, expected} <- boundary_variants() do
      assert {:ok, group} = Adapter.maybe_create_remote_actor(%{"id" => variant_id(name)})

      dims = Bonfire.Boundaries.Presets.group_dimension_slugs(group)

      for {dim, want} <- expected do
        assert dims[dim] == want,
               "#{name}: expected #{dim} to be #{inspect(want)}, got #{inspect(dims[dim])} (full dims: #{inspect(dims)})"
      end
    end
  end

  # ------------------------------------------------------------------

  defp boundary_variants do
    [
      {"open", %{}, %{membership: "open", participation: "anyone"}},
      {"approve", %{"manuallyApprovesFollowers" => true}, %{membership: "on_request"}},
      {"modsonly", %{"postingRestrictedToMods" => true}, %{participation: "moderators"}},
      {"approve_modsonly",
       %{"manuallyApprovesFollowers" => true, "postingRestrictedToMods" => true},
       %{membership: "on_request", participation: "moderators"}}
    ]
  end

  defp variant_id(name), do: "https://lemmy.local/c/variant_#{name}"

  # everything the mock serves: each community actor, each announced object and its author, plus the
  # boundary-permutation variants
  defp served do
    from_implementors = served_for(@implementors)

    variants =
      Enum.map(boundary_variants(), fn {name, overrides, _expected} ->
        {variant_id(name), community_variant(name, overrides)}
      end)

    Map.new(from_implementors ++ variants)
  end

  defp community_variant(name, overrides) do
    ap_id = variant_id(name)

    fixture("lemmy", "community_actor.json")
    |> Map.merge(%{
      "id" => ap_id,
      "preferredUsername" => "variant_#{name}",
      "inbox" => "#{ap_id}/inbox",
      "outbox" => "#{ap_id}/outbox",
      "followers" => "#{ap_id}/followers"
    })
    |> Map.merge(overrides)
    |> put_in(["publicKey", "id"], "#{ap_id}#main-key")
    |> put_in(["publicKey", "owner"], ap_id)
  end

  # An announce carries its ids all the way down, and two announces sharing them are one post to us,
  # so a variant of a captured fixture needs its own at every level or the second is deduped away.
  defp variant_of(announce, suffix) do
    announce
    |> Map.update!("id", &"#{&1}/#{suffix}")
    |> update_in(["object", "id"], &"#{&1}/#{suffix}")
    |> update_in(["object", "object", "id"], &"#{&1}/#{suffix}")
  end

  # The post of a relayed `Create` is taken from its origin unless the relayer is a group we follow, so a variant's post has to be served there under its own id, as the captured one is.
  defp serve_posts_of(announces) do
    also_served =
      Map.new(announces, fn a -> {a["object"]["object"]["id"], a["object"]["object"]} end)

    served = Map.merge(served(), also_served)

    mock(fn
      %{method: :get, url: url} ->
        if body = served[url], do: json(body), else: %Tesla.Env{status: 404, body: ""}

      %{method: :post} ->
        %Tesla.Env{status: 202, body: ""}
    end)
  end
end
