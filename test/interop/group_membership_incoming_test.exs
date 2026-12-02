defmodule Bonfire.Federate.ActivityPub.GroupMembershipIncomingTest do
  @moduledoc """
  Remote actors joining, following and leaving one of our groups.

  A `Follow` is ambiguous and nothing in the message resolves it: from Lemmy it means "join", from Mobilizon it means only "subscribe", and Mobilizon sends `Join` for the other. So the rule is to always do the act you were sent, and add the other half only for an actor who was not already following. A `Follow` therefore ALWAYS produces a follow and SOMETIMES also membership, never a join alone.

  Routing is by `{activity_type, object_type}`, which ingest tries before `activity_type` alone, so `Categories` claiming `{"Follow", "Group"}` takes the Group case while `Follows`' plain `"Follow"` keeps handling everyone else.

  In-process rather than through a peer: both halves are ours, so what a second instance would add is the wire, not the mapping. The dance tests come after.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  import Tesla.Mock

  alias Bonfire.Classify.Categories
  alias Bonfire.Classify.Simulate
  alias Bonfire.Federate.ActivityPub.Simulate, as: APSimulate
  alias ActivityPub.Federator.Transformer

  @remote_actor "https://lemmy.local/u/joiner"

  setup do
    mock(fn
      %{method: :get, url: @remote_actor} ->
        json(APSimulate.actor_json(@remote_actor, "joiner"))

      %{method: :post} ->
        %Tesla.Env{status: 202, body: ""}

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    creator = fake_user!()
    group = Simulate.fake_group!(creator)

    assert :ok =
             Bonfire.Classify.Boundaries.replace(group, creator, %{
               membership: "open",
               visibility: "global",
               participation: "anyone",
               default_content_visibility: "public"
             })

    {:ok, actor} = ActivityPub.Actor.get_cached(pointer: group)

    %{creator: creator, group: group, group_ap_id: actor.ap_id}
  end

  defp membership_activity(type, group_ap_id, actor \\ @remote_actor) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "type" => type,
      "id" => "#{actor}/#{String.downcase(type)}/#{System.unique_integer([:positive])}",
      "actor" => actor,
      "object" => group_ap_id,
      "to" => [group_ap_id]
    }
  end

  defp undo(activity, actor \\ @remote_actor) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "type" => "Undo",
      "id" => "#{activity["id"]}/undo",
      "actor" => actor,
      "object" => activity,
      "to" => activity["to"]
    }
  end

  defp remote_user do
    {:ok, user} =
      Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_and_create_by_uri(@remote_actor)

    user
  end

  describe "an incoming Follow" do
    test "from an actor with no relationship makes them a member and a follower", %{
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Follow", group_ap_id))

      user = remote_user()

      assert Categories.member?(user, group)
      assert Bonfire.Social.Graph.Follows.following?(user, group)
    end

    # Lemmy re-sends its `Follow` periodically to keep a subscription alive, so a repeat has to be free rather than an error the sender sees, and must not widen anything.
    test "repeated leaves exactly one follow and no upgrade", %{
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Follow", group_ap_id))
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Follow", group_ap_id))

      user = remote_user()

      assert Bonfire.Social.Graph.Follows.following?(user, group)
      assert Categories.member?(user, group)
    end

    # Someone already subscribed chose that; a `Follow` arriving again is the same choice restated, not a request for more.
    test "from an existing follower adds no membership", %{group: group, group_ap_id: group_ap_id} do
      user = remote_user()

      assert {:ok, _} =
               Bonfire.Social.Graph.Follows.follow(user, group, skip_boundary_check: true)

      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Follow", group_ap_id))

      assert Bonfire.Social.Graph.Follows.following?(user, group)
      refute Categories.member?(user, group)
    end
  end

  # an outgoing `Follow` WE made as the remote person, which would have to be signed as them. Filtered by actor because the group's creator follows it on creation, and that one is ours to send. `Outgoing.maybe_federate/4` refusing a remote subject is what enforces this today, so this pins the outcome whichever layer keeps it
  defp local_follows_made do
    ActivityPub.Object
    |> repo().all()
    |> Enum.filter(
      &(&1.data["type"] == "Follow" and &1.local and &1.data["actor"] == @remote_actor)
    )
  end

  # the `Accept`s the group sent for the remote actor's activities of this type
  defp accepts_of(type, group_ap_id) do
    ActivityPub.Object
    |> repo().all()
    |> Enum.filter(fn %{local: local, data: data} ->
      object = data["object"]

      local and data["type"] == "Accept" and data["actor"] == group_ap_id and
        is_map(object) and object["type"] == type and object["actor"] == @remote_actor
    end)
  end

  # a group we only MIRROR: its members are its own instance's to decide, and our mirror learns the outcome from the group's own answer
  @mirror "https://elsewhere.local/groups/cooks"

  defp mirror!(openness) do
    group_json =
      APSimulate.actor_json(@mirror, "cooks", %{"type" => "Group", "openness" => openness})

    mock(fn
      %{method: :get, url: @remote_actor} ->
        json(APSimulate.actor_json(@remote_actor, "joiner"))

      %{method: :get, url: @mirror} ->
        json(group_json)

      %{method: :post} ->
        %Tesla.Env{status: 202, body: ""}

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    {:ok, mirror} = Bonfire.Federate.ActivityPub.Adapter.maybe_create_remote_actor(group_json)
    {:ok, mirror} = Categories.get(id(mirror), skip_boundary_check: true)
    mirror
  end

  defp join_requested?(user, group),
    do: Bonfire.Social.Requests.requested?(user, Bonfire.Boundaries.Verbs.get_id!(:join), group)

  describe "a Join or Follow aimed at a group we only mirror" do
    for type <- ["Join", "Follow"], openness <- ["open", "moderated"] do
      test "a #{type} of a #{openness} mirror changes nothing here, and is not accepted for it",
           %{
             group: group,
             group_ap_id: group_ap_id
           } do
        mirror = mirror!(unquote(openness))

        # the control: the same activity at our own open group reaches the handler, and is accepted
        assert {:ok, _} =
                 Transformer.handle_incoming(membership_activity(unquote(type), group_ap_id))

        user = remote_user()
        assert Categories.member?(user, group)
        assert [_] = accepts_of(unquote(type), group_ap_id)

        result = Transformer.handle_incoming(membership_activity(unquote(type), @mirror))

        # a refusal a retry won't change: the delivery job is cancelled, not retried. The Follow is refused before our handler, as it was
        if unquote(type) == "Join",
          do: assert({:cancel, _} = result, "got #{inspect(result)}")

        refute Categories.member?(user, mirror), "added to the members of a group we do not host"
        refute join_requested?(user, mirror), "filed a join request for a group we do not host"
        refute Bonfire.Social.Graph.Follows.following?(user, mirror)

        assert accepts_of(unquote(type), @mirror) == [],
               "answered in the name of a group hosted elsewhere"
      end
    end
  end

  describe "an incoming Join" do
    # A peer that sends `Join` (Mobilizon) sends `Follow` separately, but gets a group's content by being a member. Our delivery goes to followers, so a remote member is made a LOCAL follower: recorded here, federated nowhere, and tied to the `Join` so leaving removes it.
    test "makes them a member and a local follower, sending nothing as them", %{
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Join", group_ap_id))

      user = remote_user()

      assert Categories.member?(user, group)

      assert Bonfire.Social.Graph.Follows.following?(user, group),
             "a member the group's posts never reach, since they are delivered to followers"

      assert local_follows_made() == [],
             "the follow is ours to record, not theirs to send: nothing may go out as them"
    end

    # A copy of our own group's actor stored as a remote object (no pointer) was found on an instance, and every Join to the group then failed with "no local group to act on": the group's URL resolved to that row before the local actor. The row is put here as it was found, since this test is about an instance that already holds one.
    test "still makes them a member, and is accepted, when a remote copy of our group's actor is stored",
         %{group: group, group_ap_id: group_ap_id} do
      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: group)

      repo().insert!(%ActivityPub.Object{
        id: Ecto.UUID.generate(),
        data: actor.data,
        local: false
      })

      assert {:ok, %{local: false, pointer_id: nil}} =
               ActivityPub.Object.get_cached(ap_id: group_ap_id),
             "control: the group's own URL finds the stray copy"

      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Join", group_ap_id))

      assert Categories.member?(remote_user(), group)
      assert [_] = accepts_of("Join", group_ap_id)
    end

    # How such a copy gets made: a document from elsewhere listing actors in full (as NodeBB and Smithereen do), which ingest stores as remote actors, ours included
    test "is still accepted after a collection from elsewhere lists our group's actor in full, which stores no copy of it",
         %{group: group, group_ap_id: group_ap_id} do
      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: group)

      ActivityPub.Federator.Fetcher.fetch_collection(
        %{
          "type" => "OrderedCollection",
          "id" => "https://lemmy.local/c/elsewhere/narrower",
          "totalItems" => 1,
          "orderedItems" => [actor.data]
        },
        mode: true,
        fetch_collection_entries: true
      )

      assert [] ==
               ActivityPub.Object
               |> repo().all()
               |> Enum.filter(&(&1.data["id"] == group_ap_id and not &1.local)),
             "a remote copy of our own group was stored"

      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Join", group_ap_id))

      assert Categories.member?(remote_user(), group)
      assert [_] = accepts_of("Join", group_ap_id)
    end

    test "then an incoming Leave ends both the membership and that follow", %{
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Join", group_ap_id))
      user = remote_user()

      assert Bonfire.Social.Graph.Follows.following?(user, group),
             "control: the Join made them one"

      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Leave", group_ap_id))

      refute Categories.member?(user, group)

      refute Bonfire.Social.Graph.Follows.following?(user, group),
             "the follow was made for their membership, so it goes with it"
    end

    # the follow is theirs once they send a `Follow` of their own, so leaving the group must not take it
    test "then their own Follow, then a Leave, keeps them following", %{
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Join", group_ap_id))
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Follow", group_ap_id))

      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Leave", group_ap_id))

      user = remote_user()
      refute Categories.member?(user, group)

      assert Bonfire.Social.Graph.Follows.following?(user, group),
             "they asked to follow, so leaving the group is not unsubscribing them"
    end
  end

  describe "an incoming Leave" do
    test "drops membership and keeps the follow", %{group: group, group_ap_id: group_ap_id} do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Follow", group_ap_id))

      user = remote_user()
      assert Categories.member?(user, group)

      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Leave", group_ap_id))

      refute Categories.member?(user, group)

      assert Bonfire.Social.Graph.Follows.following?(user, group),
             "leaving a group is not unsubscribing from it, which is what lets someone keep reading after they go"
    end
  end

  # A follow they sent themselves outlives their membership only where the group still lets a non-member follow, since `:follow` is granted by the group's visibility and a members-only group grants it to its members alone
  describe "an incoming Leave from a members-only group" do
    # TODO: the incoming Follow (and Leave) can't resolve a members-only local group by its ap_id, since the adapter looks it up with the read access of the service actor, which can't see such a group; decide whether remote members of members-only groups are supported before these can pass
    @describetag :todo

    setup %{creator: creator, group: group} do
      assert :ok =
               Bonfire.Classify.Boundaries.replace(group, creator, %{
                 membership: "invite_only",
                 visibility: "members:private",
                 participation: "group_members",
                 default_content_visibility: "members:private"
               })

      # added by hand: an `invite_only` group refuses a `Join`, and this is about what a `Leave` leaves behind
      user = remote_user()
      {:ok, circle} = Bonfire.Boundaries.Scaffold.Groups.members_circle(group)
      Bonfire.Boundaries.Circles.add_to_circles(user, circle, skip_boundary_check: true)

      %{user: user}
    end

    defp post_in(creator, group, text) do
      {:ok, post} =
        Bonfire.Posts.publish(
          current_user: creator,
          post_attrs: %{post_content: %{html_body: "<p>#{text}</p>"}},
          boundary: "mentions",
          publish_in: uid(group)
        )

      post
    end

    test "drops a follow they sent themselves, since non-members may not follow", %{
      user: user,
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Follow", group_ap_id))

      assert Categories.member?(user, group), "control: a member"
      assert Bonfire.Social.Graph.Follows.following?(user, group), "control: following"
      assert Bonfire.Boundaries.can?(user, :follow, group), "control: members may follow"

      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Leave", group_ap_id))

      refute Categories.member?(user, group)

      refute Bonfire.Boundaries.can?(user, :follow, group),
             "control: the group lets only its members follow, which they no longer are"

      refute Bonfire.Social.Graph.Follows.following?(user, group),
             "a follow nobody could make now is a leftover, not a choice the group still allows"
    end

    test "stops the group's later posts reaching them", %{
      creator: creator,
      user: user,
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Follow", group_ap_id))

      assert Bonfire.Social.FeedLoader.feed_contains?(
               :my,
               post_in(creator, group, "while a member"),
               current_user: user
             ),
             "control: a member's feed gets the group's posts"

      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Leave", group_ap_id))

      refute Bonfire.Social.FeedLoader.feed_contains?(
               :my,
               post_in(creator, group, "after they left"),
               current_user: user
             )
    end
  end

  # `Undo{Follow}` is ambiguous in exactly the way `Follow` is, and the two peer families need opposite answers from the same message. Lemmy has no `Leave` at all, so `Undo{Follow}` is the only way its users can leave; Mobilizon distinguishes, so for its users the same message must be unsubscribing and nothing more. Reading every peer as one or the other strands the other family.
  #
  # Both paths are pinned here, and what resolves them is recording how the MEMBERSHIP was created: one that came from a `Follow` is linked to it and goes when that `Follow` is undone, one that came from a `Join` is linked to the `Join` instead, so an `Undo{Follow}` finds nothing to remove and only the subscription stops.
  describe "an incoming Undo of a Follow, from a peer that distinguishes (Mobilizon-shaped)" do
    # The story the whole separation exists for: join a group, stop reading its feed, stay a member.
    test "stops the follow and leaves membership alone", %{group: group, group_ap_id: group_ap_id} do
      # bind it, so the activity that gets undone is the one that was sent: `membership_activity/3` mints a fresh id each call, and the mechanism under test resolves the undo by that id
      follow = membership_activity("Follow", group_ap_id)

      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Join", group_ap_id))
      assert {:ok, _} = Transformer.handle_incoming(follow)

      user = remote_user()
      assert Categories.member?(user, group)
      assert Bonfire.Social.Graph.Follows.following?(user, group)

      assert {:ok, _} = Transformer.handle_incoming(undo(follow))

      refute Bonfire.Social.Graph.Follows.following?(user, group)

      assert Categories.member?(user, group),
             "unsubscribing from a group's feed is not leaving it, which is what `Leave` is for"
    end
  end

  # An `Undo` of a `Join` of a group is a `Leave`, and is not an answer to an event, whose module also claims `Undo` of a `Join`: routing looks at what the undone `Join` was of
  describe "an incoming Undo of a Join of a group" do
    test "removes the member, and publishes nothing into the group", %{
      group: group,
      group_ap_id: group_ap_id
    } do
      join = membership_activity("Join", group_ap_id)

      assert {:ok, _} = Transformer.handle_incoming(join)
      user = remote_user()
      assert Categories.member?(user, group), "control: the Join made them a member"

      undo = undo(join)
      assert {:ok, _} = Transformer.handle_incoming(undo)

      refute Categories.member?(user, group)

      # what `APActivities` makes of an activity it takes (tagged and boosted into the group's feed) is a pointer on the stored activity
      assert {:ok, %{pointer_id: nil}} = ActivityPub.Object.get_cached(ap_id: undo["id"])
    end
  end

  describe "an incoming Undo of a Follow, from a peer that does not (Lemmy-shaped)" do
    test "drops the membership too, since the follow is how they joined", %{
      group: group,
      group_ap_id: group_ap_id
    } do
      follow = membership_activity("Follow", group_ap_id)

      assert {:ok, _} = Transformer.handle_incoming(follow)

      user = remote_user()
      assert Categories.member?(user, group), "the control: following is how this peer joins"

      assert {:ok, _} = Transformer.handle_incoming(undo(follow))

      refute Bonfire.Social.Graph.Follows.following?(user, group)

      refute Categories.member?(user, group),
             "a peer with no `Leave` to send has only this to leave with, so membership created by the follow has to go with it"
    end
  end

  describe "a group that reviews joins" do
    setup %{creator: creator, group: group} do
      assert :ok =
               Bonfire.Classify.Boundaries.replace(group, creator, %{
                 membership: "on_request",
                 visibility: "global",
                 participation: "group_members",
                 default_content_visibility: "public"
               })

      :ok
    end

    # The same as an open group's `Join`, only later: accepting it makes them a member and a local follower, so the group's posts reach them, with nothing federated as them
    test "accepting an incoming Join makes them a member and a local follower", %{
      creator: creator,
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Join", group_ap_id))

      user = remote_user()
      refute Categories.member?(user, group), "control: the Join waits for a decision"

      assert [request] =
               Bonfire.Social.Requests.all_by_object(
                 group,
                 Bonfire.Boundaries.Verbs.get_id!(:join),
                 skip_boundary_check: true
               )

      assert {:ok, _} = Categories.accept_join_request(creator, request)

      assert Categories.member?(user, group)
      assert Bonfire.Social.Graph.Follows.following?(user, group)
      assert local_follows_made() == [], "nothing may go out as them"

      assert [_] = accepts_of("Join", group_ap_id),
             "accepted here, but their own instance is never told, so it still shows them waiting"
    end

    # Pressing Join sends both a `Follow` and a `Join` (the threadiverse reads the first as joining, Mobilizon and Bonfire the second), and a group that reviews joins reads each as a request to join, so the two must make ONE request, whichever arrives first, or its moderators see the same person asking twice
    for order <- [["Follow", "Join"], ["Join", "Follow"]] do
      test "a #{Enum.join(order, " then a ")} from the same person make one join request", %{
        group: group,
        group_ap_id: group_ap_id
      } do
        for type <- unquote(order) do
          assert {:ok, _} = Transformer.handle_incoming(membership_activity(type, group_ap_id))
        end

        assert [_] =
                 Bonfire.Social.Requests.all_by_object(
                   group,
                   Bonfire.Boundaries.Verbs.get_id!(:join),
                   skip_boundary_check: true
                 )
      end
    end

    # ignoring is how a moderator declines, and nothing is sent for it
    test "ignoring an incoming Join sends nothing back", %{
      creator: creator,
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Join", group_ap_id))

      assert [request] =
               Bonfire.Social.Requests.all_by_object(
                 group,
                 Bonfire.Boundaries.Verbs.get_id!(:join),
                 skip_boundary_check: true
               )

      assert {:ok, _} = Bonfire.Social.Requests.ignore(request, current_user: creator)

      refute Categories.member?(remote_user(), group)
      assert accepts_of("Join", group_ap_id) == []
    end
  end

  # The group is fetched for the Join with `{:any, [:see, :read, :request]}` (`Categories.group_from_ap_object/2`): someone without all three still reaches it to ask, where a plain list would need them all. An `unlisted` group, as it federates (the `activity_pub` circle may read it, which serving its actor needs: a `preview` or members-only group's isn't found, `{:error, :is_local}`) while not being listed for them
  describe "an unlisted group that reviews joins" do
    setup %{creator: creator, group: group} do
      assert :ok =
               Bonfire.Classify.Boundaries.replace(group, creator, %{
                 membership: "on_request",
                 visibility: "unlisted",
                 participation: "group_members",
                 default_content_visibility: "members:private"
               })

      :ok
    end

    test "files an incoming Join from someone who may read and ask but not see it", %{
      group: group,
      group_ap_id: group_ap_id
    } do
      user = remote_user()
      assert Bonfire.Boundaries.can?(user, :request, group), "control: they may ask"
      assert Bonfire.Boundaries.can?(user, :read, group), "control: and read it"
      refute Bonfire.Boundaries.can?(user, :see, group), "control: but it isn't listed for them"

      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Join", group_ap_id))

      assert Bonfire.Social.Requests.requested?(
               user,
               Bonfire.Boundaries.Verbs.get_id!(:join),
               group
             )

      refute Categories.member?(user, group), "waiting for a decision"
    end
  end

  describe "a moderator adding a remote person" do
    # Adding someone directly is for local people only (17 October): someone on another instance joins with their own `Follow` or `Join`, which we can't send for them. So the add is refused, and nothing is recorded as if they had joined or subscribed
    test "is refused, and makes them neither a member nor a follower", %{
      creator: creator,
      group: group
    } do
      user = remote_user()
      creator = Bonfire.Me.Fake.instance_moderator!(creator)

      assert {:error, _} = Categories.add_member(creator, group, id(user))

      refute Categories.member?(user, group)

      refute Bonfire.Social.Graph.Follows.following?(user, group),
             "only their own `Join` makes a remote member a follower"
    end

    # was, before adding was limited to local people:
    # test "makes them a member but not a follower", %{creator: creator, group: group} do
    #   user = remote_user()
    #   assert {:ok, _} = Categories.add_member(creator, group, id(user))
    #   assert Categories.member?(user, group), "control: the add itself worked"
    #   refute Bonfire.Social.Graph.Follows.following?(user, group),
    #          "only their own `Join` makes a remote member a follower"
    # end
  end

  # The `announcement_channel` preset, read from the config rather than restated: people follow it and cannot join it, and only its moderators post. What a follower writes to it is a message to the moderators, not a post in the channel
  describe "an announcement channel" do
    @public "https://www.w3.org/ns/activitystreams#Public"

    setup %{creator: creator, group: group} do
      preset = Bonfire.Boundaries.Presets.group_preset_meta("announcement_channel")

      assert :ok =
               Bonfire.Classify.Boundaries.replace(
                 group,
                 creator,
                 Map.take(preset, [
                   :membership,
                   :visibility,
                   :participation,
                   :default_content_visibility
                 ])
               )

      :ok
    end

    defp note_to(group_ap_id, text) do
      note_id = "#{@remote_actor}/notes/#{System.unique_integer([:positive])}"

      %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "type" => "Create",
        "id" => "#{note_id}/create",
        "actor" => @remote_actor,
        "to" => [group_ap_id, @public],
        "object" => %{
          "id" => note_id,
          "type" => "Note",
          "attributedTo" => @remote_actor,
          "content" => "<p>#{text}</p>",
          "to" => [group_ap_id, @public],
          "tag" => [%{"type" => "Mention", "href" => group_ap_id, "name" => "@channel"}]
        }
      }
    end

    test "a Follow is accepted, and makes them a follower and not a member", %{
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Follow", group_ap_id))

      user = remote_user()

      assert Bonfire.Social.Graph.Follows.following?(user, group)
      refute Categories.member?(user, group)
      assert [_] = accepts_of("Follow", group_ap_id)
    end

    test "a Join is discarded", %{group: group, group_ap_id: group_ap_id} do
      Transformer.handle_incoming(membership_activity("Join", group_ap_id))

      refute Categories.member?(remote_user(), group)
      assert accepts_of("Join", group_ap_id) == []
    end

    test "a post a follower writes to it is not published by the group", %{
      creator: creator,
      group: group,
      group_ap_id: group_ap_id
    } do
      assert {:ok, _} = Transformer.handle_incoming(membership_activity("Follow", group_ap_id))

      # the group's Announce of the post, found through the post's own AP object as the other incoming post tests do (nil when the post was not stored at all)
      announce_of = fn create ->
        with {:ok, ap_object} <- ActivityPub.Object.get_cached(ap_id: create["object"]["id"]) do
          ActivityPub.Object.get_existing_announce(group_ap_id, ap_object)
        else
          _ -> nil
        end
      end

      message = note_to(group_ap_id, "a question for the moderators")
      assert {:ok, _} = Transformer.handle_incoming(message)

      refute announce_of.(message),
             "the group announced a post by someone who may not post in it"

      # the control: in a group that takes posts from anyone, the same kind of post IS announced, so the refusal above is the channel's rule and not a test that cannot see an announce
      assert :ok =
               Bonfire.Classify.Boundaries.replace(group, creator, %{
                 membership: "open",
                 visibility: "global",
                 participation: "anyone",
                 default_content_visibility: "public"
               })

      open = note_to(group_ap_id, "a post to an open group")
      assert {:ok, _} = Transformer.handle_incoming(open)

      assert %{data: %{"type" => "Announce"}} = announce_of.(open),
             "control: an open group announces it"
    end
  end

  describe "an invite-only group" do
    setup %{creator: creator, group: group} do
      assert :ok =
               Bonfire.Classify.Boundaries.replace(group, creator, %{
                 membership: "invite_only",
                 visibility: "global",
                 participation: "group_members",
                 default_content_visibility: "public"
               })

      :ok
    end

    # Decided 2026-09-08: `Reject` would be more honest about the outcome, but it resets the sender's button and invites the same request again, and silence is also what Mobilizon does. Only meaningful paired with the open-group cases above passing, since "refused" and "the handler never ran" look identical from here.
    test "discards an incoming Join, leaving no membership and no request", %{
      group: group,
      group_ap_id: group_ap_id
    } do
      Transformer.handle_incoming(membership_activity("Join", group_ap_id))

      user = remote_user()

      refute Categories.member?(user, group)

      refute Bonfire.Social.Requests.requested?(
               user,
               Bonfire.Boundaries.Verbs.get_id!(:join),
               group
             )
    end
  end
end
