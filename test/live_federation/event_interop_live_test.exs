# native events only exist with `bonfire_gatherings`, which a flavour may not include
if Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings) do
  defmodule Bonfire.Federate.ActivityPub.LiveFederation.EventInteropLiveTest do
    @moduledoc """
    Live interop probe of THEIR events against real Mobilizon, Friendica and Gancio servers: what an event looks like here, what our user's answers send and get back, and who can read it.

    The test logs in to each server itself and creates its own test events there, so nobody has to wait at the remote. Put the logins in the git-ignored `.env`, `LIVE_TEST_<SERVER>_URL`, `LIVE_TEST_<SERVER>_USER` and `LIVE_TEST_<SERVER>_PASSWORD` for `MOBILIZON`, `FRIENDICA` and `GANCIO` (a server whose three are unset is skipped), and run:

        just test-federation-live-DRAGONS extensions/bonfire_federate_activitypub/test/live_federation/event_interop_live_test.exs

    `LIVE_TEST_EVENT` (the URL of an existing open event) and `LIVE_TEST_ON_REQUEST_EVENT` (an ask-to-attend one) run the answer flow against events nobody here created. `LIVE_TEST_ACCEPT_WAIT` (seconds, default 600) is how long each step waits for the server, and `BORE_PORT` picks a fresh tunnel host.

    It acts as real people: the events it creates on the remote are deleted when each test ends, and our answers are visible to their organisers.
    """
    use Bonfire.Federate.ActivityPub.DataCase, async: false

    @moduletag :live_federation
    # committed data: the tunnelled server and the remote fetching back run outside the test process, so the sandbox transaction would hide our actors
    @moduletag db_sandbox: false
    @moduletag capture_log: false
    @moduletag timeout: :timer.minutes(60)

    alias Bonfire.Federate.ActivityPub.Testing.Interop
    alias Bonfire.Federate.ActivityPub.Testing.Interop.Events
    alias Bonfire.Gatherings.Events, as: NativeEvents
    alias Bonfire.Gatherings.RSVPs

    # how long to watch for something that is expected NOT to arrive
    @quiet_wait 60

    setup do
      Process.put(:federating, true)
      Interop.log_requests()
      :ok
    end

    defp wait, do: String.to_integer(System.get_env("LIVE_TEST_ACCEPT_WAIT") || "600")

    describe "an existing event" do
      @tag skip:
             System.get_env("LIVE_TEST_EVENT") in [nil, ""] &&
               "set LIVE_TEST_EVENT to the URL of an open event"
      test "is read with its fields, and takes going, interested and not going" do
        url = System.get_env("LIVE_TEST_EVENT")
        me = fake_user!()

        assert {:ok, event} = Events.fetch_event(url)
        fields = Events.fields(event)
        IO.inspect(fields, label: "the event as we hold it")

        assert fields.name not in [nil, ""]
        assert fields.starts
        assert fields.membership == "open", "LIVE_TEST_EVENT should be open to anyone"
        assert Bonfire.Boundaries.can?(me, :join, event), "we show no Going button for it"

        # a Gancio takes no answers, so nothing is expected back from it
        answers? = not gancio_hosted?(url)
        organiser = Events.organiser_ap_id(event)
        since = DateTime.utc_now()

        assert {:ok, _} = RSVPs.answer(me, event, :going)
        sent = our_answer(event, since)
        IO.puts("going was sent as #{inspect(sent && sent.data["type"])}")
        assert sent, "nothing was sent for going"

        if answers? do
          assert Interop.await_incoming(
                   [type: "Accept", from: organiser, about: sent.data["id"]],
                   since: since,
                   seconds: wait()
                 ),
                 "no Accept of our #{sent.data["type"]} came back"
        else
          assert_nothing_back(organiser, since)
        end

        assert :going = RSVPs.my_answer(me, event)

        for answer <- [:interested, :not_going] do
          since = DateTime.utc_now()
          assert {:ok, _} = RSVPs.answer(me, event, answer)
          assert answer == RSVPs.my_answer(me, event)

          refute Interop.await_incoming([type: "Reject", from: organiser],
                   since: since,
                   seconds: @quiet_wait
                 ),
                 "the host rejected what we sent for #{answer}"
        end
      end

      @tag skip:
             System.get_env("LIVE_TEST_ON_REQUEST_EVENT") in [nil, ""] &&
               "set LIVE_TEST_ON_REQUEST_EVENT to the URL of an ask-to-attend event"
      test "an ask-to-attend one leaves our going as a pending request" do
        me = fake_user!()

        assert {:ok, event} = Events.fetch_event(System.get_env("LIVE_TEST_ON_REQUEST_EVENT"))
        assert Events.fields(event).membership == "on_request"
        refute Bonfire.Boundaries.can?(me, :join, event)
        assert Bonfire.Boundaries.can?(me, :request, event)

        assert_pending_request(me, event)
      end
    end

    describe "a Mobilizon event" do
      @describetag skip:
                     !Events.configured?(:mobilizon) &&
                       "set LIVE_TEST_MOBILIZON_URL, _USER and _PASSWORD in .env"

      test "open: its fields, our going is accepted and recorded for its organiser only, and leaving removes it" do
        remote = Events.client(:mobilizon)
        me = fake_user!()
        {:ok, me_actor} = ActivityPub.Actor.get_cached(pointer: me)

        theirs =
          remote_event!(remote, %{
            title: title(),
            join: :open,
            image: Bonfire.Files.Simulation.image_file()
          })

        assert {:ok, event} = Events.fetch_event(theirs.ap_id)
        fields = assert_fields(event, theirs)
        assert fields.online_url == theirs.online_url
        assert fields.images >= 1, "their picture did not come with the event"
        assert fields.membership == "open"
        assert Bonfire.Boundaries.can?(me, :join, event)

        since = DateTime.utc_now()
        assert {:ok, _} = RSVPs.answer(me, event, :going)
        assert %{data: %{"type" => "Join", "id" => join_id}} = our_answer(event, since)

        assert Interop.await_incoming([type: "Accept", about: join_id],
                 since: since,
                 seconds: wait()
               ),
               "Mobilizon sent no Accept of our Join"

        assert %{"role" => "PARTICIPANT"} =
                 Interop.await_remote(
                   fn -> Events.participant(remote, theirs.uuid, me_actor.ap_id) end,
                   seconds: wait()
                 )

        assert %{going: 1} = RSVPs.counts(event)

        # only the organiser is shown who is going there
        # its refusal names the field, so that a failed request does not pass for one
        assert {:error, [_ | _] = refusals} = Events.public_participation(remote, theirs.uuid)
        assert Enum.any?(refusals, &(is_binary(&1) and &1 =~ "paginated_participant_list"))

        # Mobilizon reads no "maybe", so interested only takes the going back
        assert {:ok, _} = RSVPs.answer(me, event, :interested)
        await_gone(remote, theirs, me_actor)
        assert :interested = RSVPs.my_answer(me, event)

        assert {:ok, _} = RSVPs.answer(me, event, :going)

        assert Interop.await_remote(
                 fn -> Events.participant(remote, theirs.uuid, me_actor.ap_id) end,
                 seconds: wait()
               ),
               "going again after leaving was not recorded"

        assert {:ok, _} = RSVPs.answer(me, event, :not_going)
        await_gone(remote, theirs, me_actor)
      end

      test "ask to attend: our going is a pending request, which its organiser accepts or declines" do
        remote = Events.client(:mobilizon)
        {:ok, accepted} = with_actor(fake_user!())
        {:ok, declined} = with_actor(fake_user!())
        theirs = remote_event!(remote, %{title: title(), join: :ask})

        assert {:ok, event} = Events.fetch_event(theirs.ap_id)
        assert_fields(event, theirs)
        assert Events.fields(event).membership == "on_request"
        refute Bonfire.Boundaries.can?(accepted.user, :join, event)

        since = DateTime.utc_now()

        for person <- [accepted, declined], do: assert_pending_request(person.user, event)

        pending = fn person ->
          Interop.await_remote(
            fn -> Events.participant(remote, theirs.uuid, person.ap_id) end,
            seconds: wait()
          ) || flunk("Mobilizon never listed the request of #{person.ap_id}")
        end

        assert %{"role" => "NOT_APPROVED", "id" => yes} = pending.(accepted)
        assert %{"role" => "NOT_APPROVED", "id" => no} = pending.(declined)

        assert {:ok, _} = Events.decide_participation(remote, yes, :participant)

        assert Events.await_answer(accepted.user, event, :going, wait()),
               "their Accept did not turn our request into going"

        refute RSVPs.requested?(accepted.user, event)

        assert {:ok, _} = Events.decide_participation(remote, no, :rejected)

        assert Interop.await_incoming([type: "Reject", from: Events.organiser_ap_id(event)],
                 since: since,
                 seconds: wait()
               ),
               "no Reject came back"

        refute RSVPs.my_answer(declined.user, event)

        assert Interop.await(fn -> not RSVPs.requested?(declined.user, event) end, seconds: 60),
               "the declined request is still shown as pending"
      end
    end

    describe "a Friendica event" do
      @describetag skip:
                     !Events.configured?(:friendica) &&
                       "set LIVE_TEST_FRIENDICA_URL, _USER and _PASSWORD in .env"

      test "public: its fields, and its organiser is told of going, interested and not going" do
        remote = Events.client(:friendica)
        me = fake_user!()
        theirs = remote_event!(remote, %{title: title()})

        assert {:ok, event} = Events.fetch_event(theirs.ap_id)
        assert_fields(event, theirs)
        assert Bonfire.Boundaries.can?(me, :join, event)
        {:ok, status} = Events.resolve(remote, theirs.ap_id)

        since = DateTime.utc_now()
        assert {:ok, _} = RSVPs.answer(me, event, :going)

        assert %{data: %{"type" => "Accept"}} = our_answer(event, since),
               "a Friendica reads an Accept of the event, not this: its software may not be cached here"

        assert_listed(remote, status["id"], "attendyes", me)

        assert {:ok, _} = RSVPs.answer(me, event, :interested)
        assert_listed(remote, status["id"], "attendmaybe", me)
        refute listed?(remote, status["id"], "attendyes", me)

        assert {:ok, _} = RSVPs.answer(me, event, :not_going)
        assert_listed(remote, status["id"], "attendno", me)
        refute listed?(remote, status["id"], "attendmaybe", me)
      end

      test "private and inviting our user: only they can read it here, and their answer reaches the organiser" do
        remote = Events.client(:friendica)
        {:ok, me} = with_actor(fake_user!())
        other = fake_user!()

        # Friendica addresses a private event to contacts, so our user has to be one
        assert {:ok, contact_id} = Events.account_id(remote, me.ap_id)
        assert {:ok, _} = Events.follow_account(remote, contact_id)
        Interop.follow(remote.profile.url, as: me.user)

        theirs = remote_event!(remote, %{title: title(), allow: [contact_id]})

        pointer_id =
          Interop.await_pointer(theirs.ap_id, seconds: wait()) ||
            flunk("the private event never arrived")

        assert {:ok, event} = NativeEvents.read(pointer_id, current_user: me.user)
        refute match?({:ok, _}, NativeEvents.read(pointer_id, current_user: other))
        refute match?({:ok, _}, NativeEvents.read(pointer_id, current_user: nil))

        {status, body} = Events.unsigned_fetch(theirs.ap_id)
        refute status == 200 and to_string(body) =~ theirs.title

        if Events.configured?(:mobilizon),
          do: assert({:error, _} = Events.interact(Events.client(:mobilizon), theirs.ap_id))

        event = Bonfire.Common.Repo.maybe_preload(event, created: [creator: [character: :peered]])
        assert {:ok, _} = RSVPs.answer(me.user, event, :going)
        {:ok, status} = Events.resolve(remote, theirs.ap_id)
        assert_listed(remote, status["id"], "attendyes", me.user)
      end
    end

    describe "a Gancio event" do
      @describetag skip:
                     !Events.configured?(:gancio) &&
                       "set LIVE_TEST_GANCIO_URL, _USER and _PASSWORD in .env"

      test "published: its fields, and nothing comes back for our Join" do
        remote = Events.client(:gancio)
        me = fake_user!()

        theirs =
          remote_event!(remote, %{title: title(), image: Bonfire.Files.Simulation.image_file()})

        assert {:ok, event} = Events.fetch_event(theirs.ap_id)

        # Gancio gives a later event the id of a deleted one, so what we stored of this one would be read as that one
        on_exit(fn -> delete_stored(event, theirs.ap_id) end)
        fields = assert_fields(event, theirs)
        assert fields.online_url == theirs.online_url
        assert fields.images >= 1, "their image did not come with the event"
        assert fields.membership == "open"

        restore = Events.forward_deliveries(self())
        on_exit(restore)
        since = DateTime.utc_now()

        assert {:ok, _} = RSVPs.answer(me, event, :going)

        for %{inbox: inbox, status: status, document: document} <- Events.deliveries(),
            do: IO.puts("Gancio got #{document["type"]} at #{inbox}: HTTP #{status}")

        assert_nothing_back(Events.organiser_ap_id(event), since)
        assert :going = RSVPs.my_answer(me, event)
      end

      test "unpublished: it cannot be fetched" do
        remote = Events.client(:gancio)
        theirs = remote_event!(remote, %{title: title(), draft: true})

        {status, body} = Events.unsigned_fetch(theirs.ap_id)
        refute status == 200 and to_string(body) =~ theirs.title
        assert {:error, _} = Events.fetch_event(theirs.ap_id, 10)
      end
    end

    defp title, do: "Bonfire interop #{System.unique_integer([:positive])} #{System.os_time()}"

    # created on the remote, and deleted there when the test ends
    defp remote_event!(client, attrs) do
      assert {:ok, event} = Events.create_remote_event(client, attrs)

      on_exit(fn ->
        # printed, as live runs drop log output, and a failed delete leaves the event on someone's server
        case Events.delete_remote_event(client, event) do
          {:ok, _} ->
            IO.puts("#{client.server}: deleted #{event.ap_id}")

          error ->
            IO.puts("#{client.server}: could not delete #{event.ap_id}: #{inspect(error)}")
        end
      end)

      IO.puts("\n── #{client.server}: created #{event.ap_id} ──\n")
      event
    end

    # our copy of a remote event: its AP object, which a later fetch of the same id would be answered with, and the event
    defp delete_stored(event, ap_id) do
      object_deleted =
        with {:ok, object} <- ActivityPub.Object.get_cached(ap_id: ap_id),
             do: ActivityPub.Object.hard_delete(object)

      event_deleted = Bonfire.Social.Objects.delete(event.id, skip_boundary_check: true)

      case {object_deleted, event_deleted} do
        {{:ok, _}, {:ok, _}} -> IO.puts("here: deleted our copy of #{ap_id}")
        errors -> IO.puts("here: could not delete our copy of #{ap_id}: #{inspect(errors)}")
      end
    end

    defp with_actor(user) do
      with {:ok, actor} <- ActivityPub.Actor.get_cached(pointer: user),
           do: {:ok, %{user: user, ap_id: actor.ap_id}}
    end

    defp assert_fields(event, theirs) do
      fields = Events.fields(event)
      IO.inspect(fields, label: "the event as we hold it")

      assert fields.name == theirs.title
      assert DateTime.compare(fields.starts, theirs.starts) == :eq
      assert DateTime.compare(fields.ends, theirs.ends) == :eq
      assert (fields.place || "") =~ theirs.place
      fields
    end

    # what we sent about the event since then
    defp our_answer(event, since) do
      ap_id = Events.ap_id(event)

      Enum.find_value(["Join", "Accept", "TentativeAccept", "Reject"], fn type ->
        Interop.outgoing([type: type, about: ap_id], since)
      end)
    end

    defp assert_pending_request(user, event) do
      assert {:ok, :requested} = RSVPs.answer(user, event, :going),
             "answering a remote ask-to-attend event did not make a request (see `RSVPs.answer/4`)"

      assert RSVPs.requested?(user, event)
      refute RSVPs.my_answer(user, event)
    end

    defp assert_nothing_back(organiser, since) do
      for type <- ["Accept", "Reject"] do
        refute Interop.await_incoming([type: type, from: organiser],
                 since: since,
                 seconds: @quiet_wait
               ),
               "an unexpected #{type} came back"
      end
    end

    defp await_gone(remote, theirs, me_actor) do
      assert Interop.await_remote(
               fn -> is_nil(Events.participant(remote, theirs.uuid, me_actor.ap_id)) end,
               seconds: wait()
             ),
             "Mobilizon still lists us as a participant"
    end

    defp listed?(remote, status_id, key, user) do
      activities = Events.activities(remote, status_id)
      !!activities and Events.listed?(activities, key, user.character.username)
    end

    defp assert_listed(remote, status_id, key, user) do
      assert Interop.await_remote(fn -> listed?(remote, status_id, key, user) end,
               seconds: wait()
             ),
             "Friendica does not list us under #{key}: #{inspect(Events.activities(remote, status_id))}"
    end

    defp gancio_hosted?(url) do
      gancio = System.get_env("LIVE_TEST_GANCIO_URL")
      host = URI.parse(url).host

      (gancio not in [nil, ""] and URI.parse(gancio).host == host) or url =~ "/federation/m/"
    end
  end
end
