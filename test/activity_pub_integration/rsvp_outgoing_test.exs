# native events only exist with `bonfire_gatherings`, which a flavour may not include (its structs then do not compile)
if Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings) do
  defmodule Bonfire.Federate.ActivityPub.RSVPOutgoingTest do
    @moduledoc """
    What a local person's answer to a remote event sends out: the activity, its object and who it goes to.

    The activity depends on the answer and on how the event's host takes answers (its dialect, read from the event's own document and its host's software when the answer is sent), and a remote event can be answered only where its boundary lets the person join it: `Join` for hosts that read one, `Accept`, `TentativeAccept` and `Reject` for hosts that read those instead, withdrawn by a `Leave` or an `Undo`. Every one is addressed to the organiser alone, and reaches no follower of the person answering.
    """
    use Bonfire.Federate.ActivityPub.ConnCase, async: false
    use Oban.Testing, repo: Bonfire.Common.Repo
    import Tesla.Mock
    import Ecto.Query

    alias Bonfire.Boundaries.Controlleds
    alias Bonfire.Common.Repo
    alias Bonfire.Gatherings.Event
    alias Bonfire.Gatherings.RSVPs

    @actor "https://mocked.local/users/karen"
    @follower "https://other.local/users/dave"
    @public "https://www.w3.org/ns/activitystreams#Public"

    setup_all do
      mock_global(fn
        %{method: :get, url: @actor} ->
          json(Simulate.actor_json(@actor))

        %{method: :get, url: @follower} ->
          json(Simulate.actor_json(@follower, "dave"))

        %{method: :get, url: "https://friendica.local/profile/helpers"} ->
          json(Simulate.actor_json("https://friendica.local/profile/helpers", "helpers"))

        %{method: :get, url: "https://mocked.local/.well-known/" <> _} ->
          %Tesla.Env{status: 404, body: ""}

        env ->
          apply(ActivityPub.Test.HttpRequestMock, :request, [env])
      end)

      :ok
    end

    setup do
      me = fake_user!()
      {:ok, me_actor} = ActivityPub.Actor.get_cached(pointer: me)

      {:ok, me: me, me_actor: me_actor}
    end

    # a remote event as its host sends it, with an id on `host` (whose software the host cache may name)
    defp remote_event!(host \\ "events.local", extra \\ %{}) do
      data =
        "../fixtures/gancio/event-place.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("id", "https://#{host}/federation/m/#{Needle.UID.generate()}")
        |> Map.put("attributedTo", @actor)
        |> Map.merge(extra)

      {:ok, %Event{} = event} = receive_s2s(data)
      event
    end

    # the Friendica capture: an Event inside an `Invite`, as the host sends it
    defp invited_event! do
      invite =
        "../fixtures/friendica/event-invite.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()

      event_id = "https://friendica.local/objects/#{Needle.UID.generate()}"

      invite =
        invite
        |> Map.put("id", "#{event_id}/Invite")
        |> put_in(["object", "id"], event_id)

      {:ok, %Event{} = event} = receive_s2s(invite)
      {event, event_id}
    end

    defp receive_s2s(data) do
      {:ok, data} = ActivityPub.Federator.Transformer.handle_incoming(data)
      Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)
    end

    defp software!(host, name) do
      ActivityPub.Instances.put_host_cache(host, :software, %{name: name, version: "1"})
      on_exit(fn -> ActivityPub.Instances.delete_host_cache(host, :software) end)
    end

    defp ap_id_of(event), do: ActivityPub.Object.get_cached!(pointer: event.id).data["id"]

    defp answer!(me, event, answer), do: assert({:ok, _} = RSVPs.answer(me, event, answer))

    # everything the person's actor sent, oldest first
    defp sent(me_actor) do
      ap_id = me_actor.ap_id

      from(o in ActivityPub.Object,
        where: fragment("?->>'actor' = ?", o.data, ^ap_id),
        order_by: [asc: o.inserted_at, asc: o.id]
      )
      |> Repo.all()
    end

    defp types(activities), do: Enum.map(activities, & &1.data["type"])
    defp object_of(activity), do: ActivityPub.Object.get_ap_id(activity.data["object"])

    defp hosts_delivered_to(me_actor, activity) do
      me_actor
      |> ActivityPub.Federator.APPublisher.prepare_publish_params(activity)
      |> Enum.map(&URI.parse(&1.inbox).host)
      |> Enum.uniq()
    end

    defp follow!(remote_ap_id, me_actor) do
      {:ok, follower_actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: remote_ap_id)

      {:ok, follow} =
        ActivityPub.follow(%{actor: follower_actor, object: me_actor, local: false})

      {:ok, _} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(follow)
    end

    describe "a join-dialect event" do
      test "going sends a Join of the event, to the organiser alone", %{
        me: me,
        me_actor: me_actor
      } do
        event = remote_event!()

        answer!(me, event, :going)

        assert [%{data: %{"type" => "Join", "to" => [@actor]} = data} = join] = sent(me_actor)
        assert object_of(join) == ap_id_of(event)
        refute Map.has_key?(data, "cc")
        refute @public in List.wrap(data["to"])

        Oban.Testing.assert_enqueued(repo(),
          worker: ActivityPub.Federator.Workers.PublisherWorker,
          args: %{"op" => "publish", "activity_id" => join.id, "repo" => repo()}
        )
      end

      test "interested sends nothing to a host that reads no maybe", %{me: me, me_actor: me_actor} do
        software!("mobilizon-host.local", "mobilizon")
        event = remote_event!("mobilizon-host.local")

        answer!(me, event, :interested)

        assert [] = sent(me_actor)
        assert :interested = RSVPs.my_answer(me, event), "control: the answer is still kept here"
      end

      test "interested sends a TentativeAccept to a Bonfire or Catodon host", %{
        me: me,
        me_actor: me_actor
      } do
        for software <- ["bonfire", "catodon"] do
          software!("#{software}-host.local", software)
          event = remote_event!("#{software}-host.local")

          answer!(me, event, :interested)

          assert %{data: %{"type" => "TentativeAccept", "to" => [@actor]}} =
                   activity = List.last(sent(me_actor)),
                 "for #{software}"

          assert object_of(activity) == ap_id_of(event), "for #{software}"
        end
      end

      test "going then not going sends a Leave to a Mobilizon or Catodon host", %{
        me: me,
        me_actor: me_actor
      } do
        for software <- ["mobilizon", "catodon"] do
          software!("#{software}-host.local", software)
          event = remote_event!("#{software}-host.local")

          answer!(me, event, :going)
          before = sent(me_actor)
          answer!(me, event, :not_going)

          assert %{data: %{"type" => "Leave", "to" => [@actor]}} =
                   leave = List.last(sent(me_actor)),
                 "for #{software}"

          assert object_of(leave) == ap_id_of(event), "for #{software}"
          assert length(sent(me_actor)) == length(before), "the Join is gone, the Leave is new"
        end
      end

      test "going then not going sends an Undo of the Join to any other host", %{
        me: me,
        me_actor: me_actor
      } do
        event = remote_event!()

        answer!(me, event, :going)
        assert [%{data: %{"type" => "Join", "id" => join_id}}] = sent(me_actor)

        answer!(me, event, :not_going)

        assert [%{data: %{"type" => "Undo", "to" => [@actor]}} = undo] = sent(me_actor)
        assert object_of(undo) == join_id
      end

      test "not going with no earlier Join sends nothing", %{me: me, me_actor: me_actor} do
        event = remote_event!()

        answer!(me, event, :not_going)

        assert [] = sent(me_actor)
      end

      test "going then interested on a Mobilizon host withdraws the Join with a Leave, and the next Join is withdrawn too",
           %{
             me: me,
             me_actor: me_actor
           } do
        software!("mobilizon-host.local", "mobilizon")
        event = remote_event!("mobilizon-host.local")

        answer!(me, event, :going)
        answer!(me, event, :interested)
        assert ["Leave"] = types(sent(me_actor))

        answer!(me, event, :going)
        answer!(me, event, :not_going)
        assert ["Leave", "Leave"] = types(sent(me_actor))
      end

      test "going then interested withdraws the Join, then sends a TentativeAccept to a Bonfire host",
           %{me: me, me_actor: me_actor} do
        software!("bonfire-host.local", "bonfire")
        event = remote_event!("bonfire-host.local")

        answer!(me, event, :going)
        assert [%{data: %{"type" => "Join", "id" => join_id}}] = sent(me_actor)

        answer!(me, event, :interested)

        assert ["Undo", "TentativeAccept"] = types(sent(me_actor))
        assert [undo, tentative] = sent(me_actor)
        assert object_of(undo) == join_id
        assert object_of(tentative) == ap_id_of(event)
      end
    end

    describe "an accept-dialect event" do
      test "going sends an Accept of the event to a Friendica host, to the organiser alone", %{
        me: me,
        me_actor: me_actor
      } do
        {event, event_id} = invited_event!()
        software!("friendica.local", "friendica")

        answer!(me, event, :going)

        assert [
                 %{
                   data: %{
                     "type" => "Accept",
                     "to" => ["https://friendica.local/profile/helpers"]
                   }
                 } = accept
               ] =
                 sent(me_actor)

        assert object_of(accept) == event_id
      end

      test "going sends an Accept of the event, not of an Invite, to a Hubzilla, streams or forte host",
           %{me: me, me_actor: me_actor} do
        for software <- ["hubzilla", "streams", "forte"] do
          {event, event_id} = invited_event!()
          software!("friendica.local", software)

          answer!(me, event, :going)

          assert %{data: %{"type" => "Accept"}} = accept = List.last(sent(me_actor)),
                 "for #{software}"

          assert object_of(accept) == event_id, "for #{software}"
        end
      end

      test "interested sends a TentativeAccept, and not going a Reject", %{
        me: me,
        me_actor: me_actor
      } do
        {event, event_id} = invited_event!()
        software!("friendica.local", "friendica")

        answer!(me, event, :interested)
        assert [%{data: %{"type" => "TentativeAccept"}} = tentative] = sent(me_actor)
        assert object_of(tentative) == event_id

        {other, other_id} = invited_event!()
        answer!(me, other, :not_going)

        assert %{data: %{"type" => "Reject"}} = reject = List.last(sent(me_actor))
        assert object_of(reject) == other_id
      end

      test "changing the answer first sends an Undo of the earlier one", %{
        me: me,
        me_actor: me_actor
      } do
        {event, event_id} = invited_event!()
        software!("friendica.local", "friendica")

        answer!(me, event, :going)
        assert [%{data: %{"type" => "Accept", "id" => accept_id}}] = sent(me_actor)

        answer!(me, event, :not_going)

        assert ["Undo", "Reject"] = types(sent(me_actor))
        assert [undo, reject] = sent(me_actor)
        assert object_of(undo) == accept_id

        assert %{"type" => "Accept", "id" => ^accept_id} = undo.data["object"],
               "the Undo embeds it"

        assert object_of(reject) == event_id
        assert undo.data["to"] == ["https://friendica.local/profile/helpers"]
      end
    end

    describe "a none-dialect event" do
      test "is not answered: refused as it cannot be joined, nothing stored, nothing sent", %{
        me: me,
        me_actor: me_actor
      } do
        event = remote_event!("events.local", %{"joinMode" => "external"})
        refute Bonfire.Boundaries.can?(me, :join, event)

        for answer <- [:going, :interested, :not_going] do
          assert {:error, _} = RSVPs.answer(me, event, answer)
        end

        assert nil == RSVPs.my_answer(me, event)
        assert [] = sent(me_actor)
      end

      test "sends nothing even when it can be joined", %{me: me, me_actor: me_actor} do
        event = remote_event!("events.local", %{"joinMode" => "external"})
        Controlleds.add_acls(event, :everyone_may_join, skip_boundary_check: true)

        for answer <- [:going, :interested, :not_going] do
          answer!(me, event, answer)
        end

        assert [] = sent(me_actor)
      end
    end

    describe "who hears of an answer" do
      # control: with the same setup, an activity that should reach the followers does, so the assertions below can tell a fan-out
      test "a public post of the person answering is delivered to their remote follower", %{
        me: me,
        me_actor: me_actor
      } do
        follow!(@follower, me_actor)

        {:ok, post} =
          Bonfire.Posts.publish(
            current_user: me,
            post_attrs: %{post_content: %{html_body: "<p>for everyone</p>"}},
            boundary: "public"
          )

        assert {:ok, _} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(post)
        {:ok, %{data: %{"id" => ap_id}}} = ActivityPub.Object.get_cached(pointer: post)
        assert %{} = create = ActivityPub.Object.get_activity_for_object_ap_id(ap_id)

        assert "other.local" in hosts_delivered_to(me_actor, create)
      end

      test "no follower of the person answering gets any of it", %{me: me, me_actor: me_actor} do
        follow!(@follower, me_actor)
        software!("bonfire-host.local", "bonfire")
        bonfire_event = remote_event!("bonfire-host.local")
        {friendica_event, _} = invited_event!()
        software!("friendica.local", "friendica")

        # each activity is checked when it is made, as a later answer deletes the one it withdraws
        delivered =
          for {event, answers} <- [
                {bonfire_event, [:going, :interested, :not_going, :going]},
                {friendica_event, [:going, :interested, :not_going]}
              ],
              answer <- answers,
              reduce: [] do
            delivered ->
              known = sent(me_actor) |> Enum.map(& &1.id)
              answer!(me, event, answer)

              delivered ++
                for activity <- sent(me_actor), activity.id not in known do
                  {activity.data["type"], hosts_delivered_to(me_actor, activity)}
                end
          end

        assert Enum.sort(Enum.uniq(Enum.map(delivered, &elem(&1, 0)))) ==
                 ["Accept", "Join", "Reject", "TentativeAccept", "Undo"]

        for {type, hosts} <- delivered do
          assert hosts in [["mocked.local"], ["friendica.local"]],
                 "#{type} went to #{inspect(hosts)}"
        end
      end
    end

    describe "inviting a person elsewhere" do
      setup %{me: me, me_actor: me_actor} do
        {:ok, invitee} = Bonfire.Federate.ActivityPub.Simulate.fake_remote_user()
        invitee = Repo.maybe_preload(invitee, character: [:peered])

        # control: with the same setup, an activity that should reach the followers does (see "who hears of an answer")
        follow!(@follower, me_actor)

        {:ok, me: me, invitee: invitee}
      end

      defp local_event!(me, opts) do
        {:ok, event} =
          Bonfire.Gatherings.Events.create(
            [
              current_user: me,
              event_attrs: %{
                post_content: %{name: "A gathering"},
                time_span: %{
                  has_beginning: DateTime.add(DateTime.utc_now(), 3600, :second),
                  has_end: DateTime.add(DateTime.utc_now(), 7200, :second)
                }
              }
            ]
            |> Keyword.merge(opts)
          )

        event
      end

      defp invites(me_actor), do: Enum.filter(sent(me_actor), &(&1.data["type"] == "Invite"))

      # the JSON that goes to each inbox, with the inboxes
      defp published(me_actor, activity) do
        me_actor
        |> ActivityPub.Federator.APPublisher.prepare_publish_params(activity)
        |> Enum.map(&{URI.parse(&1.inbox).host, Jason.decode!(&1.json)})
      end

      test "an invitation to an invite-only event sends the Invite to them alone (the follower gets nothing), with the event inside",
           %{me: me, me_actor: me_actor, invitee: invitee} do
        event = local_event!(me, boundary: "mentions", membership: "invite_only")

        assert {:error, _} = ActivityPub.Object.get_cached(pointer: event.id),
               "control: the event has no AP object before it is invited to"

        assert {:ok, _} = RSVPs.invite(me, invitee, event)

        # the event got its AP object for the Invite, and its Create went to no one
        assert %ActivityPub.Object{data: %{"type" => "Create"}} =
                 create =
                 ActivityPub.Object.get_activity_for_object_ap_id(ap_id_of(event))

        refute_enqueued(
          worker: ActivityPub.Federator.Workers.PublisherWorker,
          args: %{"op" => "publish", "activity_id" => create.id, "repo" => repo()}
        )

        assert Bonfire.Boundaries.can?(invitee, :read, event), "control: they were granted read"

        assert [%{data: %{"to" => [@actor]} = data} = invite] = invites(me_actor)
        refute Map.has_key?(data, "cc")
        refute @public in List.wrap(data["to"])
        assert data["actor"] == me_actor.ap_id

        assert [{"mocked.local", %{"type" => "Invite", "object" => object}}] =
                 published(me_actor, invite)

        assert %{"type" => "Event", "id" => object_id} = object
        assert object_id == ap_id_of(event)
      end

      test "a nudge on an open event sends the Invite with the event inside, to them alone",
           %{me: me, me_actor: me_actor, invitee: invitee} do
        event = local_event!(me, boundary: "public", membership: "open")
        assert Bonfire.Boundaries.can?(invitee, :read, event), "control: they can read it"

        assert {:ok, _} = RSVPs.invite(me, invitee, event)

        assert [%{data: %{"to" => [@actor]}} = invite] = invites(me_actor)

        assert [
                 {"mocked.local",
                  %{"type" => "Invite", "object" => %{"type" => "Event"} = object}}
               ] =
                 published(me_actor, invite)

        assert object["id"] == ap_id_of(event)
      end

      test "an invitee loaded as the invite picker loads them (no peering preloaded) still gets the Invite",
           %{me: me, me_actor: me_actor, invitee: invitee} do
        event = local_event!(me, boundary: "mentions", membership: "invite_only")
        [loaded] = Bonfire.Common.Needles.list!([invitee.id], current_user: me)

        assert {:ok, _} = RSVPs.invite(me, loaded, event)

        assert [%{data: %{"to" => [@actor]}}] = invites(me_actor)
      end

      test "inviting again, or someone of ours, sends nothing more", %{
        me: me,
        me_actor: me_actor,
        invitee: invitee
      } do
        event = local_event!(me, boundary: "mentions", membership: "invite_only")

        assert {:ok, _} = RSVPs.invite(me, invitee, event)
        assert {:ok, _} = RSVPs.invite(me, invitee, event)
        assert {:ok, _} = RSVPs.invite(me, fake_user!(), event)

        assert [_one] = invites(me_actor)
      end
    end

    describe "boosting a remote event" do
      test "sends an Announce of it", %{me: me} do
        event = remote_event!()

        assert {:ok, boost} = Bonfire.Social.Boosts.boost(me, event)

        assert %ActivityPub.Object{data: %{"type" => "Announce"}} =
                 announce = Bonfire.Federate.ActivityPub.Outgoing.ap_activity!(boost)

        assert object_of(announce) == ap_id_of(event)
      end
    end
  end
end
