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
            "startTime" => from_now(3600),
            "endTime" => from_now(7200),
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

    defp from_now(seconds),
      do: DateTime.utc_now() |> DateTime.add(seconds, :second) |> DateTime.to_iso8601()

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
    defp remote_event!(extra \\ %{}) do
      event_id = "https://events.local/federation/m/#{Needle.UID.generate()}"

      data =
        "../fixtures/gancio/event-place.json"
        |> Path.expand(__DIR__)
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("id", event_id)
        |> Map.put("attributedTo", @remote_organiser)
        # the capture's own dates have passed, and an ended event takes no answers
        |> Map.put("startTime", from_now(3600))
        |> Map.put("endTime", from_now(7200))
        |> Map.merge(extra)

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

      test "that the joiner undoes while it waits is taken off the organiser's list", %{
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        join = mobilizon_join(event_ap_id, organiser_actor.ap_id)
        receive!(join)
        remote = remote_user!(@mobilizon_person)
        assert RSVPs.requested?(remote, event), "control: the Join is a pending request"

        receive!(undo(join))

        refute RSVPs.requested?(remote, event)
        assert nil == RSVPs.my_answer(remote, event)
      end

      test "that the joiner undoes once accepted takes the answer away", %{
        organiser: organiser,
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        join = mobilizon_join(event_ap_id, organiser_actor.ap_id)
        receive!(join)
        remote = remote_user!(@mobilizon_person)

        {:ok, request} =
          Bonfire.Social.Requests.get(remote, join_verb(), event, skip_boundary_check: true)

        assert {:ok, _} = Bonfire.Social.Requests.accept(request.id, current_user: organiser)
        assert :going = RSVPs.my_answer(remote, event)

        receive!(undo(join))

        assert nil == RSVPs.my_answer(remote, event)
      end

      test "sends no Accept when the organiser declines the request", %{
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

    describe "the organiser of a remote event answering our request to attend" do
      setup do
        {event, remote_event_id} = remote_event!(%{"joinMode" => "restricted"})
        me = fake_user!()
        {:ok, me_actor} = ActivityPub.Actor.get_cached(pointer: me)

        assert {:ok, :requested} = RSVPs.answer(me, event, :going)
        assert [join] = sent_by(me_actor)

        # where the requester's open pages hear that the request was answered
        Bonfire.Common.Config.endpoint_module().subscribe(
          Bonfire.Social.Requests.answered_topic(me, event)
        )

        {:ok,
         remote_event: event,
         remote_event_id: remote_event_id,
         me: me,
         me_actor: me_actor,
         join: join}
      end

      defp sent_by(actor) do
        ap_id = actor.ap_id

        ActivityPub.Object
        |> repo().all()
        |> Enum.filter(&(&1.local and &1.data["actor"] == ap_id))
      end

      # the organiser's answer to our `Join`, naming it by its id or embedding it
      defp answer_to(type, actor, join, object, me_actor),
        do: activity(type, actor, object.(join), %{"to" => [me_actor.ap_id]})

      defp by_id(join), do: join.data["id"]
      defp embedded(join), do: join.data

      defp assert_told_of_the_answer(me, event) do
        assert_receive {{Bonfire.UI.Common.ComponentID, :send_updates},
                        {Bonfire.Gatherings.Web.EventRSVPLive, event_id,
                         %{request_answered: true}}}

        assert event_id == event.id
        refute Bonfire.Social.Requests.requested?(me, join_verb(), event)
      end

      for {how, object} <- [{"by its id", :by_id}, {"embedded", :embedded}] do
        test "an Accept of the Join, #{how}, records our person as going and sends nothing back",
             %{
               remote_event: event,
               me: me,
               me_actor: me_actor,
               join: join
             } do
          object =
            case unquote(object) do
              :by_id -> &by_id/1
              :embedded -> &embedded/1
            end

          receive!(answer_to("Accept", @remote_organiser, join, object, me_actor))

          assert :going = RSVPs.my_answer(me, event)
          assert %{going: 1, interested: 0} = RSVPs.counts(event)
          assert_told_of_the_answer(me, event)
          assert [%{data: %{"type" => "Join"}}] = sent_by(me_actor)
        end
      end

      test "a Reject of the Join records no answer", %{
        remote_event: event,
        me: me,
        me_actor: me_actor,
        join: join
      } do
        receive!(answer_to("Reject", @remote_organiser, join, &by_id/1, me_actor))

        assert nil == RSVPs.my_answer(me, event)
        assert %{going: 0, interested: 0} = RSVPs.counts(event)
        assert_told_of_the_answer(me, event)
        assert [%{data: %{"type" => "Join"}}] = sent_by(me_actor)

        # asking again sends a new Join, with nothing to withdraw
        assert {:ok, :requested} = RSVPs.answer(me, event, :going)
        assert ["Join", "Join"] = Enum.map(sent_by(me_actor), & &1.data["type"])
      end

      defp told_about(user, event),
        do: Enum.filter(notifications(user), &(&1.activity.object_id == event.id))

      test "an Accept notifies our person that they are going", %{
        remote_event: event,
        me: me,
        me_actor: me_actor,
        join: join
      } do
        assert [] == told_about(me, event), "control: nothing while the request waits"

        receive!(answer_to("Accept", @remote_organiser, join, &by_id/1, me_actor))

        assert [told] = told_about(me, event)
        assert told.activity.subject_id == me.id
      end

      test "control: a Reject notifies nobody", %{
        remote_event: event,
        me: me,
        me_actor: me_actor,
        join: join
      } do
        receive!(answer_to("Reject", @remote_organiser, join, &by_id/1, me_actor))

        assert [] == told_about(me, event)
      end

      test "control: an Accept from someone who isn't the organiser notifies nobody", %{
        remote_event: event,
        me: me,
        me_actor: me_actor,
        join: join
      } do
        remote_user!(@follower)

        assert {:cancel, _} =
                 Transformer.handle_incoming(
                   answer_to("Accept", @follower, join, &by_id/1, me_actor)
                 )

        assert [] == told_about(me, event)
      end

      test "a Reject after the Accept takes the going away", %{
        remote_event: event,
        me: me,
        me_actor: me_actor,
        join: join
      } do
        receive!(answer_to("Accept", @remote_organiser, join, &by_id/1, me_actor))
        assert :going = RSVPs.my_answer(me, event)

        receive!(answer_to("Reject", @remote_organiser, join, &by_id/1, me_actor))

        assert nil == RSVPs.my_answer(me, event)
      end

      test "after the Accept, going again changes nothing and not going withdraws the Join", %{
        remote_event: event,
        me: me,
        me_actor: me_actor,
        join: join
      } do
        receive!(answer_to("Accept", @remote_organiser, join, &by_id/1, me_actor))

        assert {:ok, _} = RSVPs.answer(me, event, :going)
        assert :going = RSVPs.my_answer(me, event)
        refute Bonfire.Social.Requests.requested?(me, join_verb(), event)
        assert [%{data: %{"type" => "Join"}}] = sent_by(me_actor)

        assert {:ok, _} = RSVPs.answer(me, event, :not_going)
        assert [%{data: %{"type" => "Undo"}}] = sent_by(me_actor)
      end

      # (control: cancelled before the organiser's answer was read at all)
      test "an Accept from someone who isn't the event's organiser is cancelled", %{
        remote_event: event,
        me: me,
        me_actor: me_actor,
        join: join
      } do
        remote_user!(@follower)

        assert {:cancel, _} =
                 Transformer.handle_incoming(
                   answer_to("Accept", @follower, join, &by_id/1, me_actor)
                 )

        assert Bonfire.Social.Requests.requested?(me, join_verb(), event)
        assert nil == RSVPs.my_answer(me, event)
      end

      # an account on the event's own host is not its organiser either
      test "an Accept from another account on the event's host is cancelled", %{
        remote_event: event,
        remote_event_id: remote_event_id,
        me: me,
        me_actor: me_actor,
        join: join
      } do
        neighbour = "https://#{URI.parse(remote_event_id).host}/users/neighbour"

        Tesla.Mock.mock(fn
          %{method: :get, url: ^neighbour} ->
            json(Simulate.actor_json(neighbour, "neighbour"))

          env ->
            apply(ActivityPub.Test.HttpRequestMock, :request, [env])
        end)

        remote_user!(neighbour)

        assert {:cancel, _} =
                 Transformer.handle_incoming(
                   answer_to("Accept", neighbour, join, &by_id/1, me_actor)
                 )

        assert Bonfire.Social.Requests.requested?(me, join_verb(), event)
        assert nil == RSVPs.my_answer(me, event)
      end
    end

    describe "who organises a remote event" do
      @second_organiser "https://other.local/users/dave"
      @group "https://events.local/groups/choir"
      @moderator "https://events.local/users/moderator"
      @member "https://events.local/users/member"

      setup do
        Tesla.Mock.mock(fn
          %{method: :get, url: @group} ->
            json(Simulate.actor_json(@group, "choir", %{"type" => "Group"}))

          %{method: :get, url: @moderator} ->
            json(Simulate.actor_json(@moderator, "moderator"))

          %{method: :get, url: @member} ->
            json(Simulate.actor_json(@member, "member"))

          %{method: :get, url: @second_organiser} ->
            json(Simulate.actor_json(@second_organiser, "dave"))

          %{method: :get, url: @friendica_person} ->
            json(Simulate.actor_json(@friendica_person, "answerer"))

          %{method: :get, url: @remote_organiser} ->
            json(Simulate.actor_json(@remote_organiser))

          env ->
            apply(ActivityPub.Test.HttpRequestMock, :request, [env])
        end)

        :ok
      end

      # our person asks to attend an event hosted elsewhere, and the `Join` that was sent
      defp asked!(extra) do
        {event, _} = remote_event!(Map.put(extra, "joinMode", "restricted"))
        me = fake_user!()
        {:ok, me_actor} = ActivityPub.Actor.get_cached(pointer: me)
        assert {:ok, :requested} = RSVPs.answer(me, event, :going)
        assert [join] = sent_by(me_actor)

        {event, me, me_actor, join}
      end

      defp accept_from(actor, join, me_actor),
        do: Transformer.handle_incoming(answer_to("Accept", actor, join, &by_id/1, me_actor))

      defp assert_settled(actor, {event, me, me_actor, join}) do
        assert {:ok, _} = accept_from(actor, join, me_actor)
        assert :going = RSVPs.my_answer(me, event)
      end

      defp assert_refused(actor, {event, me, me_actor, join}) do
        assert {:cancel, _} = accept_from(actor, join, me_actor)
        assert Bonfire.Social.Requests.requested?(me, join_verb(), event)
        assert nil == RSVPs.my_answer(me, event)
      end

      # a group we hold, with its moderator, and someone who is only a member
      defp group! do
        group = remote_user!(@group)
        moderator = remote_user!(@moderator)
        remote_user!(@member)

        {:ok, circle} = Bonfire.Classify.Categories.moderators_circle(group)

        {:ok, _} =
          Bonfire.Boundaries.Circles.add_to_circles(moderator, circle, skip_boundary_check: true)
      end

      test "each actor in attributedTo: an Invite from the second lets our person in" do
        remote_user!(@second_organiser)

        {event, event_id} =
          remote_event!(%{
            "attributedTo" => [@remote_organiser, @second_organiser],
            "joinMode" => "invite"
          })

        person = fake_user!()
        {:ok, %{ap_id: ap_id}} = ActivityPub.Actor.get_cached(pointer: person)

        receive!(activity("Invite", @second_organiser, event_id, %{"to" => [ap_id]}))

        for verb <- [:see, :read, :join],
            do: assert(Bonfire.Boundaries.can?(person, verb, event), "may #{verb}")
      end

      test "each actor in attributedTo: an Accept of our Join from the second settles it" do
        remote_user!(@second_organiser)
        asked = asked!(%{"attributedTo" => [@remote_organiser, @second_organiser]})

        assert_settled(@second_organiser, asked)
      end

      # naming no actor, or a person who posted it for the group (Mobilizon's shape)
      for {posted_by, extra} <- [{"the group alone", %{}}, {"a member", %{"actor" => @member}}] do
        test "a group's event posted by #{posted_by}: an Accept from its moderator settles our request" do
          group!()

          asked = asked!(Map.put(unquote(Macro.escape(extra)), "attributedTo", @group))

          assert_settled(@moderator, asked)
        end

        test "a group's event posted by #{posted_by}: an Accept from a plain member is cancelled" do
          group!()

          asked = asked!(Map.put(unquote(Macro.escape(extra)), "attributedTo", @group))

          assert_refused(@member, asked)
        end
      end

      # FEP-8a8e `organizers`, beside an entry with only a name and a page, as Lauti sends
      defp organizers do
        %{
          "type" => "Collection",
          "totalItems" => 2,
          "items" => [
            %{"type" => "Person", "id" => @second_organiser, "name" => "Dave"},
            %{"name" => "group1", "content" => "a choir", "url" => @friendica_person}
          ]
        }
      end

      test "an organizers entry that is an actor we hold counts" do
        remote_user!(@second_organiser)

        assert_settled(@second_organiser, asked!(%{"organizers" => organizers()}))
      end

      test "an organizers entry with only a name and a page does not count" do
        remote_user!(@friendica_person)

        assert_refused(@friendica_person, asked!(%{"organizers" => organizers()}))
      end
    end

    describe "our event once it has ended" do
      # moves the event in time, as waiting would
      defp moved(event, starts_in, ends_in) do
        import Ecto.Query

        from(t in Bonfire.Data.Time.TimeSpan, where: t.id == ^event.id)
        |> repo().update_all(
          set: [
            has_beginning: DateTime.add(DateTime.utc_now(), starts_in, :second),
            has_end: DateTime.add(DateTime.utc_now(), ends_in, :second)
          ]
        )

        repo().get!(Event, event.id)
      end

      defp ended(event), do: moved(event, -7200, -3600)
      defp upcoming(event), do: moved(event, 3600, 7200)

      defp rejects_sent(organiser_actor) do
        Enum.filter(sent_by(organiser_actor), &(&1.data["type"] == "Reject"))
      end

      defp assert_rejected(organiser_actor, join) do
        assert [%{data: data}] = rejects_sent(organiser_actor)
        assert data["to"] == [@mobilizon_person]
        assert ActivityPub.Object.get_ap_id(data["object"]) == join["id"]
      end

      test "records no Join, and answers it with a Reject", %{
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        event = ended(event)
        join = mobilizon_join(event_ap_id, organiser_actor.ap_id)

        receive!(join)

        assert nil == RSVPs.my_answer(remote_user!(@mobilizon_person), event)
        assert %{going: 0, interested: 0} = RSVPs.counts(event)
        assert [] = accepts_sent(organiser_actor)
        assert_rejected(organiser_actor, join)
      end

      for withdrawal <- ["Leave", "Undo"] do
        test "keeps the answer a #{withdrawal} would withdraw, and answers with a Reject of the Join",
             %{organiser_actor: organiser_actor, event: event, event_ap_id: event_ap_id} do
          event = upcoming(event)
          join = mobilizon_join(event_ap_id, organiser_actor.ap_id)
          receive!(join)
          event = ended(event)

          case unquote(withdrawal) do
            "Leave" -> receive!(mobilizon_leave(event_ap_id, organiser_actor.ap_id))
            "Undo" -> receive!(undo(join))
          end

          assert :going = RSVPs.my_answer(remote_user!(@mobilizon_person), event)
          assert_rejected(organiser_actor, join)
        end
      end

      test "while one still ahead takes the Join and accepts it", %{
        organiser_actor: organiser_actor,
        event: event,
        event_ap_id: event_ap_id
      } do
        event = upcoming(event)

        receive!(mobilizon_join(event_ap_id, organiser_actor.ap_id))

        assert :going = RSVPs.my_answer(remote_user!(@mobilizon_person), event)
        assert [_] = accepts_sent(organiser_actor)
        assert [] = rejects_sent(organiser_actor)
      end
    end

    describe "an Invite from elsewhere" do
      defp local_person! do
        person = fake_user!()
        {:ok, %{ap_id: ap_id}} = ActivityPub.Actor.get_cached(pointer: person)
        {person, ap_id}
      end

      defp invite(inviter, event, to), do: activity("Invite", inviter, event, %{"to" => to})

      # the Friendica capture (an Event inside an `Invite`), from our mocked Friendica person and addressed to one of ours
      defp friendica_invite(to) do
        event_id = "https://friendica.local/objects/#{Needle.UID.generate()}"

        data =
          "../fixtures/friendica/event-invite.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()
          |> Map.merge(%{
            "id" => "#{event_id}/Invite",
            "actor" => @friendica_person,
            "to" => [to]
          })
          |> update_in(
            ["object"],
            &Map.merge(&1, %{"id" => event_id, "attributedTo" => @friendica_person})
          )

        {data, event_id}
      end

      # the event held under an AP id, by its stored object
      defp held_event(ap_id) do
        case ActivityPub.Object.get_cached(ap_id: ap_id) do
          {:ok, %{pointer_id: id}} when is_binary(id) -> repo().get(Event, id)
          _ -> nil
        end
      end

      defp event_count, do: repo().aggregate(Event, :count)

      defp invited?(person, event) do
        import Ecto.Query

        from(e in Bonfire.Data.Edges.Edge,
          where:
            e.subject_id == ^person.id and e.object_id == ^event.id and
              e.table_id == ^Bonfire.Gatherings.RSVP.Invited.__pointers__(:table_id)
        )
        |> repo().exists?()
      end

      test "with an event we do not hold creates it once, records the invitation and tells the invitee" do
        {me, my_ap_id} = local_person!()
        {data, event_id} = friendica_invite(my_ap_id)
        before = event_count()

        receive!(data)

        assert %Event{} = event = held_event(event_id)
        assert event_count() == before + 1
        assert invited?(me, event)
        assert Enum.any?(notifications(me), &(&1.activity.object_id == event.id))
        assert nil == RSVPs.my_answer(me, event)
      end

      test "with an event we hold makes no other, and a second to another person records theirs too" do
        {event, event_id} = remote_event!()
        {me, my_ap_id} = local_person!()
        {other, other_ap_id} = local_person!()
        before = event_count()

        receive!(invite(@remote_organiser, event_id, [my_ap_id]))

        assert invited?(me, event)
        refute invited?(other, event)

        receive!(invite(@remote_organiser, event_id, [other_ap_id]))

        assert invited?(other, event)
        assert event_count() == before
      end

      test "from the organiser of an invite-only event lets the invitee answer going" do
        {event, event_id} = remote_event!(%{"joinMode" => "invite"})
        {me, my_ap_id} = local_person!()
        refute Bonfire.Boundaries.can?(me, :join, event), "control: not before the invitation"

        receive!(invite(@remote_organiser, event_id, [my_ap_id]))

        assert invited?(me, event)
        assert {:ok, _} = RSVPs.answer(me, event, :going)
        assert :going = RSVPs.my_answer(me, event)
      end

      test "from the organiser of an invite-only event gives the invitee no :invite, as only the host offers invitations" do
        {event, event_id} = remote_event!(%{"joinMode" => "invite"})
        {me, my_ap_id} = local_person!()

        receive!(invite(@remote_organiser, event_id, [my_ap_id]))

        for verb <- [:see, :read, :join] do
          assert Bonfire.Boundaries.can?(me, verb, event), "may #{verb}"
        end

        refute Bonfire.Boundaries.can?(me, :invite, event)
        assert {:error, _} = RSVPs.invite(me, remote_user!(@friendica_person), event)
      end

      for join_mode <- ["free", "invite"] do
        test "our organiser of an event hosted elsewhere (joinMode #{join_mode}) holds no :invite" do
          {me, my_ap_id} = local_person!()

          {event, _} =
            remote_event!(%{
              "attributedTo" => [@remote_organiser, my_ap_id],
              "joinMode" => unquote(join_mode)
            })

          assert my_ap_id in Bonfire.Gatherings.Events.remote_organisers(event),
                 "control: we are held as an organiser"

          refute Bonfire.Boundaries.can?(me, :invite, event)
        end
      end

      test "a viewer of a public event hosted elsewhere cannot invite to it" do
        {event, _} = remote_event!()
        {me, _} = local_person!()

        assert Bonfire.Boundaries.can?(me, :read, event), "control: they can see it"
        refute Bonfire.Boundaries.can?(me, :invite, event)
        assert {:error, _} = RSVPs.invite(me, remote_user!(@friendica_person), event)
      end

      test "from someone else to an invite-only event gives no :invite" do
        {event, event_id} = remote_event!(%{"joinMode" => "invite"})
        {me, my_ap_id} = local_person!()

        receive!(invite(@friendica_person, event_id, [my_ap_id]))

        assert invited?(me, event), "control: the invitation arrived"
        refute Bonfire.Boundaries.can?(me, :invite, event)
        refute Bonfire.Boundaries.can?(me, :join, event)
      end

      test "from someone else to an invite-only event is a nudge, which grants nothing" do
        {event, event_id} = remote_event!(%{"joinMode" => "invite"})
        {me, my_ap_id} = local_person!()
        assert Bonfire.Boundaries.can?(me, :read, event), "control: they can see it"

        receive!(invite(@friendica_person, event_id, [my_ap_id]))

        assert invited?(me, event)
        refute Bonfire.Boundaries.can?(me, :join, event)
      end

      test "of our event is recorded only from someone who may invite to it", %{
        organiser: organiser
      } do
        {:ok, event} =
          Bonfire.Gatherings.Events.create(
            current_user: organiser,
            boundary: "public",
            membership: "invite_only",
            event_attrs: %{
              post_content: %{name: "By invitation"},
              time_span: %{
                has_beginning: DateTime.add(DateTime.utc_now(), 3600, :second),
                has_end: DateTime.add(DateTime.utc_now(), 7200, :second)
              }
            }
          )

        {:ok, %{data: %{"id" => event_ap_id}}} = ActivityPub.Object.get_cached(pointer: event)

        {me, my_ap_id} = local_person!()
        inviter = remote_user!(@friendica_person)
        before = event_count()

        receive!(invite(@friendica_person, event_ap_id, [my_ap_id]))

        refute invited?(me, event), "control: they may not invite"
        refute Bonfire.Boundaries.can?(me, :join, event)

        {:ok, acl} =
          Bonfire.Boundaries.Acls.get_or_create_object_custom_acl(event,
            skip_boundary_check: true
          )

        for verb <- [:see, :read, :invite],
            do:
              Bonfire.Boundaries.Grants.grant(inviter.id, acl.id, verb, true,
                skip_boundary_check: true
              )

        receive!(invite(@friendica_person, event_ap_id, [my_ap_id]))

        assert invited?(me, event)
        assert Bonfire.Boundaries.can?(me, :join, event)
        assert event_count() == before
      end
    end

    describe "an answer to our Invite" do
      # the organiser invites the person elsewhere, and the `Invite` we sent for it
      defp invite_ours!(organiser, organiser_actor, event) do
        person = remote_user!(@friendica_person)
        assert {:ok, _} = RSVPs.invite(organiser, person, event)

        assert [invite] =
                 Enum.filter(sent_by(organiser_actor), &(&1.data["type"] == "Invite"))

        {person, invite}
      end

      # addressed to the inviter, who sent the `Invite`
      defp answer_invite(type, actor, %{"actor" => inviter} = invite),
        do: activity(type, actor, invite, %{"to" => [inviter]})

      defp answer_invite(type, actor, invite_id, inviter),
        do: activity(type, actor, invite_id, %{"to" => [inviter]})

      for {how, ref} <- [{"by its id", :id}, {"inline", :inline}] do
        test "names it #{how}: Accept is going, TentativeAccept interested, Reject not going",
             %{organiser: organiser, organiser_actor: organiser_actor, event: event} do
          {person, invite} = invite_ours!(organiser, organiser_actor, event)

          for {type, answer} <- [
                {"Accept", :going},
                {"TentativeAccept", :interested},
                {"Reject", :not_going}
              ] do
            receive!(
              if unquote(ref) == :id,
                do:
                  answer_invite(type, @friendica_person, invite.data["id"], organiser_actor.ap_id),
                else: answer_invite(type, @friendica_person, invite.data)
            )

            assert RSVPs.my_answer(person, event) == answer
          end

          assert [] = accepts_sent(organiser_actor)
        end
      end

      test "an Undo of the Accept removes the answer", %{
        organiser: organiser,
        organiser_actor: organiser_actor,
        event: event
      } do
        {person, invite} = invite_ours!(organiser, organiser_actor, event)

        accept =
          answer_invite("Accept", @friendica_person, invite.data["id"], organiser_actor.ap_id)

        receive!(accept)
        assert :going = RSVPs.my_answer(person, event)

        receive!(undo(accept))

        assert nil == RSVPs.my_answer(person, event)
      end

      test "from someone it was not sent to records nothing", %{
        organiser: organiser,
        organiser_actor: organiser_actor,
        event: event
      } do
        {_person, invite} = invite_ours!(organiser, organiser_actor, event)
        other = remote_user!(@mobilizon_person)

        receive!(
          answer_invite("Accept", @mobilizon_person, invite.data["id"], organiser_actor.ap_id)
        )

        assert nil == RSVPs.my_answer(other, event)
      end
    end
  end
end
