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
        # the capture's own dates have passed, and an ended event takes no answers
        |> Map.put("startTime", from_now(3600))
        |> Map.put("endTime", from_now(7200))
        |> Map.merge(extra)

      {:ok, %Event{} = event} = receive_s2s(data)
      event
    end

    defp from_now(seconds),
      do: DateTime.utc_now() |> DateTime.add(seconds, :second) |> DateTime.to_iso8601()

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

    describe "an event from a host whose software is not cached" do
      # a host no test has asked about yet, so nothing is cached for it
      defp unknown_host do
        host = "software-#{Needle.UID.generate()}.local"
        on_exit(fn -> ActivityPub.Instances.delete_host_cache(host, :software) end)
        host
      end

      # answers for this host's nodeinfo as `software`, and tells the test each time it is asked
      defp nodeinfo!(host, software) do
        test_pid = self()
        index = "https://#{host}/.well-known/nodeinfo"
        document = "https://#{host}/nodeinfo/2.0"

        Tesla.Mock.mock(fn
          %{method: :get, url: ^index} ->
            send(test_pid, {:nodeinfo_asked, host})

            json(%{
              "links" => [
                %{"rel" => "http://nodeinfo.diaspora.software/ns/schema/2.0", "href" => document}
              ]
            })

          %{method: :get, url: ^document} ->
            json(%{"version" => "2.0", "software" => %{"name" => software, "version" => "1"}})

          env ->
            apply(ActivityPub.Test.HttpRequestMock, :request, [env])
        end)
      end

      test "going asks the host what it runs, and sends a Friendica an Accept", %{
        me: me,
        me_actor: me_actor
      } do
        host = unknown_host()
        event = remote_event!(host)
        nodeinfo!(host, "friendica")

        answer!(me, event, :going)

        assert ["Accept"] = types(sent(me_actor))
        assert_received {:nodeinfo_asked, ^host}
      end

      test "going sends a Mobilizon a Join", %{me: me, me_actor: me_actor} do
        host = unknown_host()
        event = remote_event!(host)
        nodeinfo!(host, "mobilizon")

        answer!(me, event, :going)

        assert ["Join"] = types(sent(me_actor))
      end

      test "a host already cached is not asked again", %{me: me, me_actor: me_actor} do
        host = unknown_host()
        software!(host, "friendica")
        event = remote_event!(host)
        nodeinfo!(host, "mobilizon")

        answer!(me, event, :going)

        assert ["Accept"] = types(sent(me_actor))
        refute_received {:nodeinfo_asked, ^host}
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

    # an event inside an answer carries its organiser as `attributedTo`, so a host that checks it against the signer distrusts the delivery and asks for the answer again by id (Friendica)
    describe "what a delivered answer names" do
      # the `object` of the JSON delivered for an activity
      defp delivered_object(me_actor, activity) do
        assert [{_, %{"object" => object}} | _] = published(me_actor, activity)
        object
      end

      test "an Accept, TentativeAccept or Reject of an event is delivered naming it by its id alone",
           %{me: me, me_actor: me_actor} do
        for {answer, type} <- [
              going: "Accept",
              interested: "TentativeAccept",
              not_going: "Reject"
            ] do
          {event, event_id} = invited_event!()
          software!("friendica.local", "friendica")

          answer!(me, event, answer)

          assert %{data: %{"type" => ^type}} = activity = List.last(sent(me_actor))
          assert delivered_object(me_actor, activity) == event_id, "for a #{type}"
        end

        software!("bonfire-host.local", "bonfire")
        event = remote_event!("bonfire-host.local")

        answer!(me, event, :interested)

        assert %{data: %{"type" => "TentativeAccept"}} = tentative = List.last(sent(me_actor))
        assert delivered_object(me_actor, tentative) == ap_id_of(event)
      end

      test "an answer to an Invite still names the Invite", %{me: me, me_actor: me_actor} do
        for answer <- [:going, :interested, :not_going] do
          event = remote_event!()
          invite_id = invite_me!(ap_id_of(event), me_actor)

          answer!(me, event, answer)

          object = delivered_object(me_actor, List.last(sent(me_actor)))
          assert ActivityPub.Object.get_ap_id(object) == invite_id, "for #{answer}"
        end
      end

      test "an Accept of a Follow and a Create still hold their object", %{
        me: me,
        me_actor: me_actor
      } do
        follow!(@follower, me_actor)

        assert %{data: %{"type" => "Accept"}} = accept = List.last(sent(me_actor))
        assert %{"type" => "Follow"} = delivered_object(me_actor, accept)

        event = local_event!(me, boundary: "public", membership: "open")

        assert %{data: %{"type" => "Create"}} =
                 create = ActivityPub.Object.get_activity_for_object_ap_id(ap_id_of(event))

        assert %{"type" => "Event"} = delivered_object(me_actor, create)
      end
    end

    describe "an event to ask to attend" do
      defp join_verb, do: Bonfire.Boundaries.Verbs.get_id!(:join)

      test "going asks to attend: requested, no answer recorded, and a Join to the organiser alone",
           %{me: me, me_actor: me_actor} do
        event = remote_event!("events.local", %{"joinMode" => "restricted"})
        refute Bonfire.Boundaries.can?(me, :join, event)

        assert {:ok, :requested} = RSVPs.answer(me, event, :going)

        assert Bonfire.Social.Requests.requested?(me, join_verb(), event)
        assert nil == RSVPs.my_answer(me, event)

        assert [%{data: %{"type" => "Join", "to" => [@actor]} = data} = join] = sent(me_actor)
        assert object_of(join) == ap_id_of(event)
        refute Map.has_key?(data, "cc")

        # asking again is the same one request
        assert {:ok, :requested} = RSVPs.answer(me, event, :going)
        assert ["Join"] = types(sent(me_actor))
      end

      test "not going while waiting takes the request back, and withdraws the Join", %{
        me: me,
        me_actor: me_actor
      } do
        event = remote_event!("events.local", %{"joinMode" => "restricted"})
        assert {:ok, :requested} = RSVPs.answer(me, event, :going)
        assert [%{data: %{"id" => join_id}}] = sent(me_actor)

        answer!(me, event, :not_going)

        refute Bonfire.Social.Requests.requested?(me, join_verb(), event)
        assert :not_going = RSVPs.my_answer(me, event)
        assert [%{data: %{"type" => "Undo", "to" => [@actor]}} = undo] = sent(me_actor)
        assert object_of(undo) == join_id
      end

      test "interested while waiting takes the request back too, with a Leave on a Mobilizon host",
           %{me: me, me_actor: me_actor} do
        software!("mobilizon-host.local", "mobilizon")
        event = remote_event!("mobilizon-host.local", %{"joinMode" => "restricted"})
        assert {:ok, :requested} = RSVPs.answer(me, event, :going)

        answer!(me, event, :interested)

        refute Bonfire.Social.Requests.requested?(me, join_verb(), event)
        assert ["Leave"] = types(sent(me_actor))
      end

      test "withdrawing the request records no answer, and it can be asked again", %{
        me: me,
        me_actor: me_actor
      } do
        event = remote_event!("events.local", %{"joinMode" => "restricted"})
        assert {:ok, :requested} = RSVPs.answer(me, event, :going)

        assert {:ok, :withdrawn} = RSVPs.withdraw_request(me, event)

        refute Bonfire.Social.Requests.requested?(me, join_verb(), event)
        assert nil == RSVPs.my_answer(me, event)
        assert ["Undo"] = types(sent(me_actor))
        assert {:ok, nil} = RSVPs.withdraw_request(me, event)

        assert {:ok, :requested} = RSVPs.answer(me, event, :going)
        assert ["Undo", "Join"] = types(sent(me_actor))
      end

      test "an invite-only event is not asked, whatever a public event lets people request", %{
        me: me,
        me_actor: me_actor
      } do
        event = remote_event!("events.local", %{"joinMode" => "invite"})

        assert {:error, _} = RSVPs.answer(me, event, :going)
        assert [] = sent(me_actor)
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

      test "to an event that was never federated, read bare from the database, still sends the Invite",
           %{me: me, me_actor: me_actor, invitee: invitee} do
        created = local_event!(me, boundary: "mentions", membership: "invite_only")
        event = Repo.get!(Event, created.id)

        assert {:error, _} = ActivityPub.Object.get_cached(pointer: event.id),
               "control: the event has no AP object before it is invited to"

        assert {:ok, _} = RSVPs.invite(me, invitee, event)

        assert [%{data: %{"to" => [@actor]}} = invite] = invites(me_actor)

        assert_enqueued(
          worker: ActivityPub.Federator.Workers.PublisherWorker,
          args: %{"op" => "publish", "activity_id" => invite.id, "repo" => repo()}
        )
      end

      test "to an ended event sends nothing", %{me: me, me_actor: me_actor, invitee: invitee} do
        event =
          local_event!(me,
            boundary: "public",
            membership: "open",
            event_attrs: %{
              post_content: %{name: "A past gathering"},
              time_span: %{
                has_beginning: DateTime.add(DateTime.utc_now(), -7200, :second),
                has_end: DateTime.add(DateTime.utc_now(), -3600, :second)
              }
            }
          )

        assert {:error, :event_ended} = RSVPs.invite(me, invitee, event)
        assert [] == invites(me_actor)
      end
    end

    describe "declining a request from elsewhere to attend our event" do
      test "queues a Reject of their Join, to them alone", %{me: me, me_actor: me_actor} do
        event = local_event!(me, boundary: "public", membership: "on_request")
        join_id = "#{@actor}/join/#{Needle.UID.generate()}"

        receive_s2s(%{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "type" => "Join",
          "id" => join_id,
          "actor" => @actor,
          "object" => ap_id_of(event),
          "to" => [me_actor.ap_id]
        })

        {:ok, remote} =
          Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_and_create_by_uri(@actor)

        {:ok, request} =
          Bonfire.Social.Requests.get(remote, join_verb(), event, skip_boundary_check: true)

        assert [] = Enum.filter(sent(me_actor), &(&1.data["type"] == "Reject")),
               "control: nothing is refused while the request waits"

        assert {:ok, _} = RSVPs.decline_request(me, request)

        assert [%{data: %{"to" => [@actor]} = data} = reject] =
                 Enum.filter(sent(me_actor), &(&1.data["type"] == "Reject"))

        assert object_of(reject) == join_id
        refute @public in (List.wrap(data["to"]) ++ List.wrap(data["cc"]))

        assert_enqueued(
          worker: ActivityPub.Federator.Workers.PublisherWorker,
          args: %{"op" => "publish", "activity_id" => reject.id, "repo" => repo()}
        )
      end
    end

    describe "answering an invitation from another server" do
      # the organiser's `Invite` of our person, as it arrives
      defp invite_me!(event_id, me_actor) do
        invite_id = "#{event_id}/invite/#{Needle.UID.generate()}"

        receive_s2s(%{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "type" => "Invite",
          "id" => invite_id,
          "actor" => @actor,
          "object" => event_id,
          "to" => [me_actor.ap_id]
        })

        invite_id
      end

      defp invited_to!(me_actor) do
        event = remote_event!()
        {event, invite_me!(ap_id_of(event), me_actor)}
      end

      for {answer, type} <- [
            going: "Accept",
            interested: "TentativeAccept",
            not_going: "Reject"
          ] do
        test "#{answer} sends a #{type} of the Invite, to the organiser alone", %{
          me: me,
          me_actor: me_actor
        } do
          {event, invite_id} = invited_to!(me_actor)

          answer!(me, event, unquote(answer))

          assert [%{data: %{"type" => unquote(type), "to" => [@actor]}} = sent] = sent(me_actor)
          assert object_of(sent) == invite_id
        end
      end

      test "leaving after accepting sends a Reject of the Invite, with no Leave or Undo", %{
        me: me,
        me_actor: me_actor
      } do
        {event, invite_id} = invited_to!(me_actor)
        answer!(me, event, :going)
        assert ["Accept"] = types(sent(me_actor))

        answer!(me, event, :not_going)

        # the Accept is only deleted here: the host gets the Reject alone
        assert [%{data: %{"type" => "Reject"}} = reject] = sent(me_actor)
        assert object_of(reject) == invite_id
      end

      test "going then interested sends an Undo of the Accept, then a TentativeAccept of the Invite",
           %{me: me, me_actor: me_actor} do
        {event, invite_id} = invited_to!(me_actor)
        answer!(me, event, :going)
        assert [%{data: %{"id" => accept_id}}] = sent(me_actor)

        answer!(me, event, :interested)

        # the Accept is deleted here once withdrawn
        assert [%{data: %{"type" => "Undo"}} = undo, tentative] = sent(me_actor)
        assert object_of(undo) == accept_id
        assert tentative.data["type"] == "TentativeAccept"
        assert object_of(tentative) == invite_id
      end

      test "names the Event to an accept-dialect host, invitation or not", %{
        me: me,
        me_actor: me_actor
      } do
        event_id = "https://friendica.local/objects/#{Needle.UID.generate()}"

        "../fixtures/friendica/event-invite.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()
        |> Map.merge(%{"id" => "#{event_id}/Invite", "to" => [me_actor.ap_id]})
        |> put_in(["object", "id"], event_id)
        |> receive_s2s()

        software!("friendica.local", "friendica")
        {:ok, %{pointer_id: id}} = ActivityPub.Object.get_cached(ap_id: event_id)

        answer!(me, Repo.get!(Event, id), :going)

        assert [%{data: %{"type" => "Accept"}} = accept] = sent(me_actor)
        assert object_of(accept) == event_id
      end

      test "a remote event our person was not invited to is joined as before", %{
        me: me,
        me_actor: me_actor
      } do
        event = remote_event!()

        answer!(me, event, :going)

        assert [%{data: %{"type" => "Join"}} = join] = sent(me_actor)
        assert object_of(join) == ap_id_of(event)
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

    describe "a remote event that has ended" do
      test "is not answered, and nothing is sent", %{me: me, me_actor: me_actor} do
        event =
          remote_event!("events.local", %{
            "startTime" => "2020-01-01T18:00:00Z",
            "endTime" => "2020-01-01T20:00:00Z"
          })

        for answer <- [:going, :interested, :not_going] do
          assert {:error, :event_ended} = RSVPs.answer(me, event, answer)
        end

        assert nil == RSVPs.my_answer(me, event)
        assert [] = sent(me_actor)
      end
    end
  end
end
