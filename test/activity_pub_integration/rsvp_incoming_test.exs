# native events only exist with `bonfire_gatherings`, which a flavour may not include (its structs then do not compile)
if Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings) do
  defmodule Bonfire.Federate.ActivityPub.RSVPIncomingTest do
    @moduledoc """
    What a remote person's answer to one of OUR events does here: it is recorded as theirs (going, interested, not going, or none after they leave or undo), counted, and told to the organiser; an open event takes a `Join` at once, answered with an `Accept` to the joiner alone. An answer to an event that is not ours is ignored, and a `Join` of a group still goes to groups.

    The events are posted over C2S, the way a client such as Lauti makes them, as that is what has an ActivityPub id other servers can answer today. The remote shapes are Mobilizon's (`Join`, `Leave` of the event) and Friendica's (`Accept`, `TentativeAccept`, `Reject` of the event).
    """
    use Bonfire.Federate.ActivityPub.ConnCase, async: false
    use Oban.Testing, repo: Bonfire.Common.Repo
    import Tesla.Mock

    alias ActivityPub.Federator.Transformer
    alias Bonfire.Gatherings.Event
    alias Bonfire.Gatherings.RSVPs

    @content_type "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\""
    @public "https://www.w3.org/ns/activitystreams#Public"
    @mobilizon_person "https://mobilizon.local/@joiner"
    @friendica_person "https://friendica.local/profile/answerer"
    @follower "https://other.local/users/dave"
    @remote_organiser "https://mocked.local/users/karen"

    setup_all do
      mock_global(fn
        %{method: :get, url: @mobilizon_person} ->
          json(Simulate.actor_json(@mobilizon_person, "joiner"))

        %{method: :get, url: @friendica_person} ->
          json(Simulate.actor_json(@friendica_person, "answerer"))

        %{method: :get, url: @follower} ->
          json(Simulate.actor_json(@follower, "dave"))

        %{method: :get, url: @remote_organiser} ->
          json(Simulate.actor_json(@remote_organiser))

        %{method: :get, url: "https://mobilizon.local/.well-known/" <> _} ->
          %Tesla.Env{status: 404, body: ""}

        %{method: :get, url: "https://friendica.local/.well-known/" <> _} ->
          %Tesla.Env{status: 404, body: ""}

        env ->
          apply(ActivityPub.Test.HttpRequestMock, :request, [env])
      end)

      :ok
    end

    setup do
      organiser = fake_user!()
      {:ok, organiser_actor} = ActivityPub.Actor.get_cached(pointer: organiser)

      # the client says nothing of who may attend, so the person's default event preset does: anyone may
      {:ok, _} =
        Bonfire.Common.Settings.put([:bonfire_gatherings, :default_event_preset], "open",
          current_user: organiser,
          scope: :user
        )

      conn =
        build_conn()
        |> assign(:current_user, organiser)
        |> put_req_header("content-type", @content_type)
        |> post(
          "#{ActivityPub.Utils.ap_base_url()}/actors/#{organiser.character.username}/outbox",
          %{
            "type" => "Event",
            "name" => "Jazz Night",
            "content" => "Come along",
            "startTime" => "2026-08-21T15:47:13Z",
            "to" => [@public]
          }
        )

      assert conn.status == 201

      event_ap_id =
        case json_response(conn, 201)["object"] do
          %{"id" => id} -> id
          id when is_binary(id) -> id
        end

      {:ok, %{pointer_id: pointer_id}} = ActivityPub.Object.get_cached(ap_id: event_ap_id)
      assert %Event{} = event = repo().get!(Event, pointer_id)

      {:ok,
       organiser: organiser,
       organiser_actor: organiser_actor,
       event: event,
       event_ap_id: event_ap_id}
    end

    # a person elsewhere, as they exist here once they have been seen
    defp remote_user!(ap_id) do
      {:ok, user} =
        Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_and_create_by_uri(ap_id)

      user
    end

    defp activity(type, actor, object, extra \\ %{}) do
      Map.merge(
        %{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "type" => type,
          "id" => "#{actor}/#{String.downcase(type)}/#{System.unique_integer([:positive])}",
          "actor" => actor,
          "object" => object
        },
        extra
      )
    end

    # Mobilizon's participation: a `Join` of the event, withdrawn by a `Leave` of it
    defp mobilizon_join(event_ap_id, organiser_ap_id),
      do:
        activity("Join", @mobilizon_person, event_ap_id, %{"to" => [organiser_ap_id], "cc" => []})

    defp mobilizon_leave(event_ap_id, organiser_ap_id),
      do:
        activity("Leave", @mobilizon_person, event_ap_id, %{
          "to" => [organiser_ap_id],
          "cc" => []
        })

    # Friendica's answers: an `Accept`, `TentativeAccept` or `Reject` of the event itself
    defp friendica_answer(type, event_ap_id, organiser_ap_id),
      do: activity(type, @friendica_person, event_ap_id, %{"to" => [organiser_ap_id]})

    defp undo(activity),
      do:
        activity("Undo", activity["actor"], activity, %{
          "id" => "#{activity["id"]}/undo",
          "to" => activity["to"]
        })

    defp receive!(data), do: assert({:ok, _} = Transformer.handle_incoming(data))

    # an event hosted elsewhere, as its host sends it, and its id
    defp remote_event! do
      event_id = "https://events.local/federation/m/#{Needle.UID.generate()}"

      data =
        "../fixtures/gancio/event-place.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("id", event_id)
        |> Map.put("attributedTo", @remote_organiser)

      {:ok, data} = Transformer.handle_incoming(data)
      {:ok, %Event{} = event} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)

      {event, event_id}
    end

    # what the organiser's actor sent back: the `Accept`s of what a remote person sent
    defp accepts_sent(organiser_actor) do
      ap_id = organiser_actor.ap_id

      ActivityPub.Object
      |> repo().all()
      |> Enum.filter(&(&1.local and &1.data["type"] == "Accept" and &1.data["actor"] == ap_id))
    end

    defp object_actor(%{data: %{"object" => %{"actor" => actor}}}), do: actor
    defp object_actor(_), do: nil

    defp hosts_delivered_to(actor, activity) do
      actor
      |> ActivityPub.Federator.APPublisher.prepare_publish_params(activity)
      |> Enum.map(&URI.parse(&1.inbox).host)
      |> Enum.uniq()
    end

    defp notifications(user) do
      case Bonfire.Social.FeedLoader.feed(:notifications, current_user: user, limit: 20) do
        %{edges: edges} -> edges
        _ -> []
      end
    end

    describe "a Mobilizon Join of our event" do
      test "is recorded as going and counted, and is answered with an Accept to the joiner alone",
           %{
             organiser: organiser,
             organiser_actor: organiser_actor,
             event: event,
             event_ap_id: event_ap_id
           } do
        # someone elsewhere follows the organiser, who must not hear of the answer
        {:ok, follower_actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @follower)

        {:ok, follow} =
          ActivityPub.follow(%{actor: follower_actor, object: organiser_actor, local: false})

        {:ok, _} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(follow)
        assert Bonfire.Social.Graph.Follows.following?(remote_user!(@follower), organiser)

        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))

        assert :going = RSVPs.my_answer(remote_user!(@mobilizon_person), event)
        assert %{going: 1, interested: 0} = RSVPs.counts(event)

        assert [%{data: data} = accept] =
                 Enum.filter(
                   accepts_sent(organiser_actor),
                   &(object_actor(&1) == @mobilizon_person)
                 )

        assert data["to"] == [@mobilizon_person]
        refute @public in (List.wrap(data["to"]) ++ List.wrap(data["cc"]))
        assert hosts_delivered_to(organiser_actor, accept) == ["mobilizon.local"]
      end

      test "twice is one answer", %{
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))
        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))

        assert %{going: 1, interested: 0} = RSVPs.counts(event)
      end

      test "is not sent back out as an answer of ours", %{
        organiser_actor: organiser_actor,
        event_ap_id: event_ap_id
      } do
        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))

        # nothing made as the remote person, which would have to be signed as them
        refute ActivityPub.Object
               |> repo().all()
               |> Enum.any?(
                 &(&1.local and &1.data["actor"] == @mobilizon_person and
                     &1.data["type"] in ["Join", "Leave", "Undo"])
               )
      end

      test "then a Leave removes the answer: no answer, not 'not going', and the count drops", %{
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))
        remote = remote_user!(@mobilizon_person)
        assert :going = RSVPs.my_answer(remote, event)

        receive!(mobilizon_leave(event_ap_id, organiser_actor.ap_id))

        assert nil == RSVPs.my_answer(remote, event)
        assert %{going: 0, interested: 0} = RSVPs.counts(event)
      end

      test "then an Undo of the Join removes the answer", %{
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        join = mobilizon_join(event_ap_id, organiser_actor.ap_id)
        receive!(join)
        remote = remote_user!(@mobilizon_person)
        assert :going = RSVPs.my_answer(remote, event)

        receive!(undo(join))

        assert nil == RSVPs.my_answer(remote, event)
        assert %{going: 0, interested: 0} = RSVPs.counts(event)
      end
    end

    describe "an event for local people only" do
      test "takes no Join from a person elsewhere: no answer, no count, no Accept", %{
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        :ok =
          Bonfire.Boundaries.Dimensions.apply_membership(event, "local:members",
            skip_boundary_check: true
          )

        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))

        assert nil == RSVPs.my_answer(remote_user!(@mobilizon_person), event)
        assert %{going: 0, interested: 0} = RSVPs.counts(event)
        assert [] = accepts_sent(organiser_actor)
      end

      test "takes no Join from a person elsewhere as a request either", %{
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        :ok =
          Bonfire.Boundaries.Dimensions.apply_membership(event, "local:members",
            skip_boundary_check: true
          )

        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))

        refute RSVPs.requested?(remote_user!(@mobilizon_person), event)
      end
    end

    describe "an event to ask to attend" do
      setup %{event: event} do
        :ok =
          Bonfire.Boundaries.Dimensions.apply_membership(event, "on_request",
            skip_boundary_check: true
          )

        :ok
      end

      defp join_verb, do: Bonfire.Boundaries.Verbs.get_id!(:join)

      test "takes a Join as a request: no answer, no count, no Accept, and the organiser is told",
           %{
             organiser: organiser,
             organiser_actor: organiser_actor,
             event: event,
             event_ap_id: event_ap_id
           } do
        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))
        remote = remote_user!(@mobilizon_person)

        assert Bonfire.Social.Requests.requested?(remote, join_verb(), event)
        assert nil == RSVPs.my_answer(remote, event)
        assert %{going: 0, interested: 0} = RSVPs.counts(event)
        assert [] = accepts_sent(organiser_actor)
        assert Enum.any?(notifications(organiser), &(&1.activity.subject_id == remote.id))
      end

      test "is answered with an Accept to the joiner alone once the organiser accepts the request, which records them as going",
           %{
             organiser: organiser,
             organiser_actor: organiser_actor,
             event: event,
             event_ap_id: event_ap_id
           } do
        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))
        remote = remote_user!(@mobilizon_person)

        {:ok, request} =
          Bonfire.Social.Requests.get(remote, join_verb(), event, skip_boundary_check: true)

        assert {:ok, _} = Bonfire.Social.Requests.accept(request.id, current_user: organiser)

        assert :going = RSVPs.my_answer(remote, event)
        assert %{going: 1, interested: 0} = RSVPs.counts(event)

        assert [%{data: data} = accept] =
                 Enum.filter(
                   accepts_sent(organiser_actor),
                   &(object_actor(&1) == @mobilizon_person)
                 )

        assert data["to"] == [@mobilizon_person]
        refute @public in (List.wrap(data["to"]) ++ List.wrap(data["cc"]))
        assert hosts_delivered_to(organiser_actor, accept) == ["mobilizon.local"]
      end

      test "sends nothing when the organiser declines the request", %{
        organiser: organiser,
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))
        remote = remote_user!(@mobilizon_person)

        {:ok, request} =
          Bonfire.Social.Requests.get(remote, join_verb(), event, skip_boundary_check: true)

        assert {:ok, _} = Bonfire.Social.Requests.ignore(request.id, current_user: organiser)

        refute Bonfire.Social.Requests.requested?(remote, join_verb(), event)
        assert nil == RSVPs.my_answer(remote, event)
        assert [] = accepts_sent(organiser_actor)
      end
    end

    describe "a Friendica answer of our event" do
      test "Accept is going, TentativeAccept interested, Reject not going, each replacing the last",
           %{organiser_actor: organiser_actor, event: event, event_ap_id: event_ap_id} do
        remote = remote_user!(@friendica_person)

        receive!(friendica_answer("Accept", event_ap_id, organiser_actor.ap_id))
        assert :going = RSVPs.my_answer(remote, event)
        assert %{going: 1, interested: 0} = RSVPs.counts(event)

        receive!(friendica_answer("TentativeAccept", event_ap_id, organiser_actor.ap_id))
        assert :interested = RSVPs.my_answer(remote, event)
        assert %{going: 0, interested: 1} = RSVPs.counts(event)

        receive!(friendica_answer("Reject", event_ap_id, organiser_actor.ap_id))
        assert :not_going = RSVPs.my_answer(remote, event)
        assert %{going: 0, interested: 0} = RSVPs.counts(event)
      end

      test "an Undo of the Accept removes the answer", %{
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        remote = remote_user!(@friendica_person)
        accept = friendica_answer("Accept", event_ap_id, organiser_actor.ap_id)

        receive!(accept)
        assert :going = RSVPs.my_answer(remote, event)

        receive!(undo(accept))

        assert nil == RSVPs.my_answer(remote, event)
        assert %{going: 0, interested: 0} = RSVPs.counts(event)
      end

      test "an Undo of the TentativeAccept removes the answer", %{
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        remote = remote_user!(@friendica_person)
        tentative = friendica_answer("TentativeAccept", event_ap_id, organiser_actor.ap_id)

        receive!(tentative)
        assert :interested = RSVPs.my_answer(remote, event)

        receive!(undo(tentative))

        assert nil == RSVPs.my_answer(remote, event)
      end

      test "gets no Accept back: only a Join is answered", %{
        organiser_actor: organiser_actor,
        event_ap_id: event_ap_id
      } do
        receive!(friendica_answer("Accept", event_ap_id, organiser_actor.ap_id))

        assert [] = accepts_sent(organiser_actor)
      end
    end

    describe "the organiser" do
      test "is notified by name of a remote answer, and sees the remote person in the list", %{
        organiser: organiser,
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))
        remote = remote_user!(@mobilizon_person)

        assert Enum.any?(notifications(organiser), &(&1.activity.subject_id == remote.id))

        assert {:ok, [%{answer: :going, person: %{id: person_id}}]} =
                 RSVPs.list_for_organiser(organiser, event)

        assert person_id == remote.id
      end
    end

    describe "an answer that is not for one of our events" do
      test "a Join of a remote event is ignored", %{organiser_actor: organiser_actor} do
        {event, remote_event_id} = remote_event!()

        receive!(mobilizon_join(remote_event_id, @remote_organiser))

        assert nil == RSVPs.my_answer(remote_user!(@mobilizon_person), event)
        assert %{going: 0, interested: 0} = RSVPs.counts(event)
        assert [] = accepts_sent(organiser_actor)
      end

      test "an Accept of a remote event is ignored too", %{organiser_actor: organiser_actor} do
        {event, remote_event_id} = remote_event!()

        receive!(friendica_answer("Accept", remote_event_id, @remote_organiser))

        assert nil == RSVPs.my_answer(remote_user!(@friendica_person), event)
        assert %{going: 0, interested: 0} = RSVPs.counts(event)
        assert [] = accepts_sent(organiser_actor)
      end
    end

    describe "the host of a remote event replying to the Join of one of our people" do
      test "an Accept of it, by its id or inline, leaves our person's answer as it was", %{
        organiser_actor: organiser_actor
      } do
        {event, remote_event_id} = remote_event!()
        me = fake_user!()
        assert {:ok, _} = RSVPs.answer(me, event, :going)

        {:ok, me_actor} = ActivityPub.Actor.get_cached(pointer: me)

        assert %{} =
                 join =
                 ActivityPub.Object
                 |> repo().all()
                 |> Enum.find(&(&1.data["type"] == "Join" and &1.data["actor"] == me_actor.ap_id))

        by_id =
          activity("Accept", @remote_organiser, join.data["id"], %{"to" => [me_actor.ap_id]})

        inline = activity("Accept", @remote_organiser, join.data, %{"to" => [me_actor.ap_id]})

        for accept <- [by_id, inline] do
          Transformer.handle_incoming(accept)

          assert :going = RSVPs.my_answer(me, event)
          assert %{going: 1, interested: 0} = RSVPs.counts(event)
          assert [] = accepts_sent(organiser_actor)
        end
      end
    end
  end
end
