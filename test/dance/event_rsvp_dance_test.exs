if Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings) do
  defmodule Bonfire.Federate.ActivityPub.Dance.EventRSVPTest do
    @moduledoc """
    Answering events between two instances: the event is hosted on the peer (its organiser is the peer's user), and our people here answer it and are invited to it. Each case checks what both instances hold.
    """
    use Bonfire.Federate.ActivityPub.SharedDataDanceCase, async: false

    @moduletag :test_instance

    require Ecto.Query
    import Bonfire.Common.Config, only: [repo: 0]
    import Bonfire.Federate.ActivityPub.SharedDataDanceCase

    alias Bonfire.Common.TestInstanceRepo
    alias Bonfire.Federate.ActivityPub.AdapterUtils
    alias Bonfire.Gatherings.Event
    alias Bonfire.Gatherings.Events
    alias Bonfire.Gatherings.RSVPs

    defp from_now(seconds), do: DateTime.add(DateTime.utc_now(), seconds, :second)

    # an event made on the peer, and fetched here unless it is only for those invited
    defp hosted_event!(context, membership, opts \\ []) do
      organiser = context[:remote][:user]

      {event_id, event_ap_id} =
        TestInstanceRepo.apply(fn ->
          {:ok, event} =
            Events.create(
              [
                current_user: organiser,
                boundary: "public",
                membership: membership,
                event_attrs: %{
                  post_content: %{name: "Dance #{System.unique_integer([:positive])}"},
                  time_span: %{has_beginning: from_now(3600), has_end: from_now(7200)}
                }
              ]
              |> Keyword.merge(opts)
            )

          {event.id, Bonfire.Common.URIs.canonical_url(event, preload_if_needed: true)}
        end)

      event =
        if Keyword.get(opts, :fetch, true) do
          assert {:ok, %Event{} = event} = AdapterUtils.get_by_url_ap_id_or_username(event_ap_id)
          event
        end

      %{id: event_id, ap_id: event_ap_id, here: event, organiser: organiser}
    end

    # a person of this instance as the peer knows them
    defp on_peer(url) do
      {:ok, there} = AdapterUtils.get_or_fetch_and_create_by_uri(url)
      there
    end

    defp url(user), do: Bonfire.Me.Characters.character_url(user)

    # a new person here for each case, so no case sees another's answers or notifications
    defp person!, do: fancy_fake_user!("Attendee")[:user]

    # what the peer holds of the person's answer and pending request
    defp held_by_host(event, person) do
      person_url = url(person)

      TestInstanceRepo.apply(fn ->
        there = on_peer(person_url)
        hosted = repo().get(Event, event.id)

        {RSVPs.my_answer(there, hosted), RSVPs.requested?(there, hosted)}
      end)
    end

    defp host_request!(event) do
      TestInstanceRepo.apply(fn ->
        assert {:ok, [%{request: request}]} =
                 RSVPs.list_requests_for_organiser(event.organiser, repo().get(Event, event.id))

        request
      end)
    end

    defp end_event!(event_id) do
      Ecto.Query.from(t in Bonfire.Data.Time.TimeSpan, where: t.id == ^event_id)
      |> repo().update_all(set: [has_beginning: from_now(-7200), has_end: from_now(-3600)])
    end

    # the activities of a type held on the current instance that name the actor
    defp activities(type, actor_ap_id) do
      Ecto.Query.from(o in ActivityPub.Object,
        where:
          fragment("?->>'type' = ?", o.data, ^type) and
            fragment("?->>'actor' = ?", o.data, ^actor_ap_id),
        order_by: [asc: o.inserted_at]
      )
      |> repo().all()
    end

    defp ap_id(user) do
      {:ok, %{ap_id: ap_id}} = ActivityPub.Actor.get_cached(pointer: user)
      ap_id
    end

    defp notified?(person, event) do
      %{edges: edges} =
        Bonfire.Social.FeedLoader.feed(:notifications, current_user: person, preload: false)

      Enum.any?(edges, &(&1.activity.object_id == event.id))
    end

    # an invite-only event on the peer, with our person invited to it by its organiser
    defp invited!(context, opts \\ []) do
      me = person!()
      me_url = url(me)

      event =
        hosted_event!(
          context,
          "invite_only",
          Keyword.merge([boundary: "mentions", fetch: false], opts)
        )

      TestInstanceRepo.apply(fn ->
        assert {:ok, _} =
                 RSVPs.invite(event.organiser, on_peer(me_url), repo().get(Event, event.id))
      end)

      assert {:ok, %{pointer_id: id}} = ActivityPub.Object.get_cached(ap_id: event.ap_id),
             "the event did not arrive inside the Invite"

      {me, %{event | here: repo().get(Event, id)}}
    end

    test "an open event: going shows to the organiser, and not going takes it away", context do
      event = hosted_event!(context, "open")
      me = person!()

      assert {:ok, _} = RSVPs.answer(me, event.here, :going)
      assert {:going, false} = held_by_host(event, me)

      assert {:ok, _} = RSVPs.answer(me, event.here, :not_going)
      assert :not_going == RSVPs.my_answer(me, event.here)
      assert {nil, false} = held_by_host(event, me)
    end

    test "ask to attend: the organiser's approval makes going on both sides", context do
      event = hosted_event!(context, "on_request")
      me = person!()

      assert {:ok, :requested} = RSVPs.answer(me, event.here, :going)
      assert RSVPs.requested?(me, event.here)
      request = host_request!(event)

      TestInstanceRepo.apply(fn ->
        assert {:ok, _} = RSVPs.accept_request(event.organiser, request)
      end)

      assert :going == RSVPs.my_answer(me, event.here)
      refute RSVPs.requested?(me, event.here)
      assert {:going, false} = held_by_host(event, me)
    end

    test "ask to attend, declined: the request goes on both sides", context do
      event = hosted_event!(context, "on_request")
      me = person!()

      assert {:ok, :requested} = RSVPs.answer(me, event.here, :going)
      request = host_request!(event)

      TestInstanceRepo.apply(fn ->
        assert {:ok, _} = RSVPs.decline_request(event.organiser, request)
      end)

      assert nil == RSVPs.my_answer(me, event.here)
      assert {nil, _} = held_by_host(event, me)
      refute RSVPs.requested?(me, event.here), "still shows as requested here"
    end

    test "withdrawing while pending clears the request on both sides", context do
      event = hosted_event!(context, "on_request")
      me = person!()

      assert {:ok, :requested} = RSVPs.answer(me, event.here, :going)
      host_request!(event)

      assert {:ok, :withdrawn} = RSVPs.withdraw_request(me, event.here)

      refute RSVPs.requested?(me, event.here)
      assert {nil, false} = held_by_host(event, me)
    end

    test "invite only: going is refused here, and nothing reaches the host", context do
      event = hosted_event!(context, "invite_only")
      me = person!()

      assert {:error, _} = RSVPs.answer(me, event.here, :going)
      assert {nil, false} = held_by_host(event, me)

      me_ap_id = ap_id(me)
      TestInstanceRepo.apply(fn -> assert [] == activities("Join", me_ap_id) end)
    end

    test "an ended event: going is refused here, and a Join sent anyway is answered with a Reject",
         context do
      event = hosted_event!(context, "open")
      me = person!()
      end_event!(event.here.id)
      TestInstanceRepo.apply(fn -> end_event!(event.id) end)

      assert {:error, :event_ended} = RSVPs.answer(me, event.here, :going)

      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: me)
      {:ok, object} = ActivityPub.Object.get_cached(ap_id: event.ap_id)
      organiser_ap_id = object.data["attributedTo"]

      assert {:ok, join} =
               ActivityPub.join(%{actor: actor, object: object, to: [organiser_ap_id]})

      assert {nil, false} = held_by_host(event, me)

      assert Enum.any?(
               activities("Reject", organiser_ap_id),
               &(ActivityPub.Object.get_ap_id(&1.data["object"]) == join.data["id"])
             ),
             "no Reject of the Join came back"
    end

    test "an Accept from someone other than the organiser leaves the request pending", context do
      event = hosted_event!(context, "on_request")
      me = person!()

      assert {:ok, :requested} = RSVPs.answer(me, event.here, :going)
      me_ap_id = ap_id(me)
      assert [join] = activities("Join", me_ap_id)

      stranger_ap_id =
        TestInstanceRepo.apply(fn ->
          stranger = fake_user!()
          {:ok, actor} = ActivityPub.Actor.get_cached(pointer: stranger)
          {:ok, received} = ActivityPub.Object.get_cached(ap_id: join.data["id"])

          ActivityPub.accept(%{actor: actor, object: received, to: [me_ap_id], local: true})
          actor.ap_id
        end)

      assert [_] = activities("Accept", stranger_ap_id), "control: the Accept arrived"
      assert RSVPs.requested?(me, event.here)
      assert nil == RSVPs.my_answer(me, event.here)
    end

    test "an invitation: our person sees the event, and their going is recorded at the host",
         context do
      {me, event} = invited!(context)

      assert notified?(me, event.here)
      assert Bonfire.Boundaries.can?(me, :read, event.here)

      assert {:ok, _} = RSVPs.answer(me, event.here, :going)
      assert {:going, false} = held_by_host(event, me)
    end

    test "an invitation declined is recorded as not going, and they may still change their mind",
         context do
      {me, event} = invited!(context)

      assert {:ok, _} = RSVPs.answer(me, event.here, :not_going)
      assert {:not_going, false} = held_by_host(event, me)

      me_url = url(me)

      TestInstanceRepo.apply(fn ->
        assert Bonfire.Boundaries.can?(on_peer(me_url), :join, repo().get(Event, event.id))
      end)
    end

    for level <- ["chain", "organisers"] do
      test "#{level}: an invitee here cannot invite another person, as only the host offers invitations",
           context do
        {me, event} = invited!(context, who_can_invite: unquote(level))
        friend = person!()
        friend_url = url(friend)

        assert {:error, _} = RSVPs.invite(me, friend, event.here)

        TestInstanceRepo.apply(fn ->
          refute Bonfire.Boundaries.can?(on_peer(friend_url), :join, repo().get(Event, event.id))
        end)
      end
    end

    test "an invitation accepted and then left: the host gets an Accept, then a Reject, of its Invite",
         context do
      {me, event} = invited!(context)
      me_ap_id = ap_id(me)

      assert {:ok, _} = RSVPs.answer(me, event.here, :going)
      assert {:going, false} = held_by_host(event, me)

      TestInstanceRepo.apply(fn -> assert [_] = activities("Accept", me_ap_id) end)

      assert {:ok, _} = RSVPs.answer(me, event.here, :not_going)
      assert {:not_going, false} = held_by_host(event, me)

      TestInstanceRepo.apply(fn -> assert [_] = activities("Reject", me_ap_id) end)
    end
  end
end
