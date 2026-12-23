# native events only exist with `bonfire_gatherings`, which a flavour may not include
if Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings) do
  defmodule Bonfire.Federate.ActivityPub.LiveFederation.EventLiveTest do
    @moduledoc """
    The OUTBOUND half of event federation: what a real server makes of OUR events, one per composer preset, who can read them, and what its answers do here.

    Opt-in with `LIVE_TEST_HOSTED_EVENT=yes`, over the bore tunnel:

        LIVE_TEST_HOSTED_EVENT=yes BORE_PORT=7 just test-federation-live-DRAGONS \\
          extensions/bonfire_federate_activitypub/test/live_federation/event_live_test.exs

    With `LIVE_TEST_MOBILIZON_*` or `LIVE_TEST_FRIENDICA_*` set (URL, USER, PASSWORD) the test opens and answers each event from that account itself. With neither, it prints the events' URLs and waits `LIVE_TEST_FOLLOW_WAIT` seconds (default 600) for a person at any remote. The Private preset needs a Friendica account (or, by hand, whoever answered the Open event) as its invitee. `LIVE_TEST_ACCEPT_WAIT` (default 600) is how long each automated step waits.

    What it CANNOT tell you is how the remote SHOWS our events and our users' answers: check that in its own UI and note it with the run's results. Gancio is not covered here, as it takes no answers and shows only actors its admin follows.
    """
    use Bonfire.Federate.ActivityPub.DataCase, async: false

    @moduletag :live_federation
    # committed data: the tunnelled server and the remote fetching back run outside the test process, so the sandbox transaction would hide our events
    @moduletag db_sandbox: false
    @moduletag capture_log: false
    @moduletag timeout: :timer.minutes(60)
    # in each describe's `skip:`, as a `@describetag skip:` overrides a `@moduletag` one
    @opted_in System.get_env("LIVE_TEST_HOSTED_EVENT") not in [nil, ""]

    alias Bonfire.Federate.ActivityPub.AdapterUtils
    alias Bonfire.Federate.ActivityPub.Testing.Interop
    alias Bonfire.Federate.ActivityPub.Testing.Interop.Events
    alias Bonfire.Gatherings.RSVPs

    setup do
      Process.put(:federating, true)
      Interop.log_requests()
      on_exit(Events.forward_deliveries(self()))
      {:ok, creator: fake_user!()}
    end

    defp wait, do: String.to_integer(System.get_env("LIVE_TEST_ACCEPT_WAIT") || "600")

    describe "seen from Mobilizon" do
      @describetag skip:
                     !(@opted_in and Events.configured?(:mobilizon)) &&
                       "set LIVE_TEST_HOSTED_EVENT=yes, and LIVE_TEST_MOBILIZON_URL, _USER and _PASSWORD in .env"

      test "Open: shown with its fields, a join is recorded and accepted, and leaving takes it back",
           %{creator: creator} do
        remote = Events.client(:mobilizon)
        {event, url} = event!(creator, "open")
        theirs = assert_shown(remote, event, url, "FREE")

        assert {:ok, _} = Events.join_event(remote, theirs["id"])
        person = remote_person!(remote)

        assert Events.await_answer(person, event, :going, wait()), "the Join was not recorded"
        assert_delivered("Accept", remote)

        assert Interop.await_remote(
                 fn -> Events.my_role(remote, theirs["id"]) == "PARTICIPANT" end,
                 seconds: wait()
               ),
               "Mobilizon did not take our Accept"

        assert_organiser_only(creator, event, person, 1)

        assert {:ok, _} = Events.leave_event(remote, theirs["id"])
        assert Events.await_answer(person, event, nil, wait()), "their Leave was not recorded"
        assert %{going: 0} = RSVPs.counts(event)
      end

      test "Ask to attend: a join is a request, which the organiser accepts or declines", %{
        creator: creator
      } do
        remote = Events.client(:mobilizon)
        person = remote_person!(remote)

        {accepted, url} = event!(creator, "ask_to_attend")
        theirs = assert_shown(remote, accepted, url, "RESTRICTED")
        assert {:ok, _} = Events.join_event(remote, theirs["id"])
        request = await_request(creator, accepted)
        refute RSVPs.my_answer(person, accepted)

        assert {:ok, _} = RSVPs.accept_request(creator, request)
        assert :going = RSVPs.my_answer(person, accepted)
        assert_delivered("Accept", remote)

        assert Interop.await_remote(
                 fn -> Events.my_role(remote, theirs["id"]) == "PARTICIPANT" end,
                 seconds: wait()
               ),
               "Mobilizon did not take our Accept"

        {declined, url} = event!(creator, "ask_to_attend")
        theirs = assert_shown(remote, declined, url, "RESTRICTED")
        assert {:ok, _} = Events.join_event(remote, theirs["id"])
        request = await_request(creator, declined)

        assert {:ok, _} = RSVPs.decline_request(creator, request)
        refute RSVPs.my_answer(person, declined)
        # nothing is sent for a decline, so theirs stays as it was
        refute Events.my_role(remote, theirs["id"]) == "PARTICIPANT"
      end

      test "Local community: an outsider gets nothing, signed or not", %{creator: creator} do
        {event, url} = event!(creator, "local_community")
        assert_outsiders_get_nothing(url, event, [:mobilizon])
        refute_delivered(event)
      end
    end

    describe "seen from Friendica" do
      @describetag skip:
                     !(@opted_in and Events.configured?(:friendica)) &&
                       "set LIVE_TEST_HOSTED_EVENT=yes, and LIVE_TEST_FRIENDICA_URL, _USER and _PASSWORD in .env"

      test "Open: each answer and its withdrawal is recorded here, and shown to the organiser only",
           %{creator: creator} do
        remote = Events.client(:friendica)
        {event, url} = event!(creator, "open")

        assert {:ok, status} = Events.resolve(remote, url)

        # its API gives an event's description as the status's content, and the name only through its calendar
        assert status["content"] =~ "A Bonfire interop test event"
        IO.inspect(status["content"], label: "as Friendica shows it (check time, place and link)")
        person = remote_person!(remote)

        for answer <- [:going, :interested, :not_going] do
          assert {:ok, _} = Events.attend(remote, status["id"], answer)

          assert Events.await_answer(person, event, answer, wait()),
                 "their #{answer} was not recorded"

          assert_organiser_only(creator, event, person, if(answer == :going, do: 1, else: 0))
        end

        # in the account's calendar once it has answered, as that gives it its own copy of the event
        theirs =
          Interop.await_remote(
            fn -> Events.calendar_event(remote, status["uri"]) end,
            seconds: wait()
          ) || flunk("the event is not in the account's Friendica calendar")

        assert theirs["name"] == Events.fields(event).name

        assert {:ok, _} = Events.attend(remote, status["id"], {:undo, :not_going})
        assert Events.await_answer(person, event, nil, wait()), "their Undo was not recorded"
      end

      test "Ask to attend: going is a request, accepted by the organiser", %{creator: creator} do
        remote = Events.client(:friendica)
        {event, url} = event!(creator, "ask_to_attend")

        assert {:ok, status} = Events.resolve(remote, url)
        person = remote_person!(remote)
        assert {:ok, _} = Events.attend(remote, status["id"], :going)

        request = await_request(creator, event)
        refute RSVPs.my_answer(person, event)
        assert {:ok, _} = RSVPs.accept_request(creator, request)
        assert :going = RSVPs.my_answer(person, event)

        # Friendica answers with an `Accept` of the event and sends no `Join`, so there is nothing of theirs to accept: it shows the person as attending from when they answer
        assert [] = Events.deliveries()
      end

      test "Local community: it is not sent to a follower, and an outsider gets nothing", %{
        creator: creator
      } do
        remote = Events.client(:friendica)
        {:ok, creator_actor} = ActivityPub.Actor.get_cached(pointer: creator)

        assert {:ok, id} = Events.account_id(remote, creator_actor.ap_id)

        # taken before following, as the server can deliver the `Follow` while its API call is still open
        since = DateTime.utc_now()
        assert {:ok, _} = Events.follow_account(remote, id)

        assert Interop.await_incoming([type: "Follow", about: creator_actor.ap_id],
                 since: since,
                 seconds: wait()
               ),
               "control: Friendica never followed our organiser"

        {open, _url} = event!(creator, "open")

        assert delivered_about(Events.deliveries(), open) != [],
               "control: a public event reaches the follower"

        {event, url} = event!(creator, "local_community")
        refute_delivered(event)
        assert_outsiders_get_nothing(url, event, [:friendica])
      end

      test "Private: the invitee alone gets the Invite and can answer", %{creator: creator} do
        remote = Events.client(:friendica)
        {event, _url} = event!(creator, "private")
        refute_delivered(event)

        invitee = remote_person!(remote)
        assert {:ok, _} = RSVPs.invite(creator, invitee, event)

        url = Events.ap_id(event) || flunk("the invited event has no AP object")
        invites = Events.deliveries()

        assert Enum.any?(invites, &(&1.document["type"] == "Invite" and &1.status in 200..299)),
               "no Invite was accepted: #{inspect(Enum.map(invites, &{&1.inbox, &1.status}))}"

        assert Enum.all?(invites, &(URI.parse(&1.inbox).host == URI.parse(remote.base).host))

        outsiders = if Events.configured?(:mobilizon), do: [:mobilizon], else: []
        assert_outsiders_get_nothing(url, event, outsiders)

        status =
          Interop.await_remote(
            fn -> match_ok(Events.resolve(remote, url)) end,
            seconds: wait()
          ) || flunk("the invitee cannot see the event on Friendica")

        assert {:ok, _} = Events.attend(remote, status["id"], :going)

        assert Events.await_answer(invitee, event, :going, wait()),
               "the invitee's answer did not come back"

        assert_organiser_only(creator, event, invitee, 1)
      end
    end

    describe "seen by a person at any remote" do
      @describetag skip:
                     (not @opted_in and "set LIVE_TEST_HOSTED_EVENT=yes") ||
                       ((Events.configured?(:mobilizon) or Events.configured?(:friendica)) &&
                          "answered through the logged-in accounts instead")

      test "one event per preset, opened and answered by hand", %{creator: creator} do
        wait = String.to_integer(System.get_env("LIVE_TEST_FOLLOW_WAIT") || "600")

        events =
          Map.new(~w(open ask_to_attend local_community private), &{&1, event!(creator, &1)})

        Events.ask_person(
          """
          open each URL from the remote and answer "going" where it lets you:
          #{Enum.map_join(events, "\n", fn {preset, {_event, url}} -> "  #{preset}: #{url}" end)}
          the last two should show nothing
          """,
          wait
        )

        {open, _} = events["open"]

        [%{person: person} | _] =
          Interop.await(fn -> answers(creator, open) end, seconds: wait) ||
            flunk("nobody answered the Open event within #{wait}s")

        assert_delivered("Accept", nil)
        assert_organiser_only(creator, open, person, 1)

        {ask, _} = events["ask_to_attend"]
        request = await_request(creator, ask, wait)
        assert {:ok, _} = RSVPs.accept_request(creator, request)

        for preset <- ["local_community", "private"] do
          {event, url} = events[preset]
          assert [] = answers(creator, event)
          assert_outsiders_get_nothing(url, event, [])
        end

        {private, url} = events["private"]
        person = Bonfire.Common.Repo.maybe_preload(person, character: [:peered])
        assert {:ok, _} = RSVPs.invite(creator, person, private)

        Events.ask_person(
          "you were invited to #{Events.ap_id(private) || url}: answer \"going\" from that notification",
          wait
        )

        assert Events.await_answer(person, private, :going, wait),
               "the invitee's answer did not come back"

        Events.ask_person(
          "now check how your server shows these events and who it says is going, and note it with the results",
          0
        )
      end
    end

    # an event of the preset, with the URL a remote would open
    defp event!(creator, preset) do
      assert {:ok, event} = Events.create_event(creator, preset)

      event =
        Bonfire.Common.Repo.maybe_preload(event, [
          :peered,
          created: [creator: [character: :peered]]
        ])

      url = Bonfire.Common.URIs.canonical_url(event)
      IO.puts("\n── #{preset}: #{url} ──\n")
      {event, url}
    end

    # the logged-in remote account, as a user here
    defp remote_person!(remote) do
      {:ok, user} = AdapterUtils.get_or_fetch_and_create_by_uri(remote.profile.url)
      Bonfire.Common.Repo.maybe_preload(user, character: [:peered])
    end

    defp match_ok({:ok, value}), do: value
    defp match_ok(_), do: nil

    defp assert_shown(remote, event, url, join_options) do
      assert {:ok, theirs} = Events.interact(remote, url)
      IO.inspect(theirs, label: "as Mobilizon holds it")
      fields = Events.fields(event)

      assert theirs["title"] == fields.name
      assert same_time?(theirs["beginsOn"], fields.starts)
      assert same_time?(theirs["endsOn"], fields.ends)
      assert theirs["onlineAddress"] == fields.online_url
      assert inspect(theirs["physicalAddress"]) =~ "Grand"
      assert theirs["picture"], "our image did not arrive"
      assert theirs["joinOptions"] == join_options, "Mobilizon would show the wrong button"
      theirs
    end

    defp same_time?(iso8601, datetime) do
      case DateTime.from_iso8601(iso8601 || "") do
        {:ok, theirs, _} -> DateTime.compare(theirs, datetime) == :eq
        _ -> false
      end
    end

    defp answers(creator, event) do
      {:ok, answers} = RSVPs.list_for_organiser(creator, event)
      answers
    end

    defp await_request(creator, event, seconds \\ nil) do
      [%{request: request} | _] =
        Interop.await(
          fn ->
            {:ok, requests} = RSVPs.list_requests_for_organiser(creator, event)
            requests
          end,
          seconds: seconds || wait()
        ) || flunk("no request to attend arrived")

      request
    end

    defp assert_organiser_only(creator, event, person, going) do
      assert Enum.any?(answers(creator, event), &(&1.person.id == person.id))
      other = fake_user!()
      assert {:error, _} = RSVPs.list_for_organiser(other, event)
      assert {:error, _} = RSVPs.list_requests_for_organiser(other, event)
      assert %{going: ^going} = RSVPs.counts(event)
    end

    # deliveries run inline, so what was made already has been sent
    defp assert_delivered(type, remote) do
      deliveries = Events.deliveries()

      assert Enum.any?(deliveries, fn %{document: document, inbox: inbox, status: status} ->
               document["type"] == type and status in 200..299 and
                 (is_nil(remote) or URI.parse(inbox).host == URI.parse(remote.base).host)
             end),
             "no #{type} was accepted: #{inspect(Enum.map(deliveries, &{&1.document["type"], &1.inbox, &1.status}))}"
    end

    defp delivered_about(deliveries, event) do
      name = Events.fields(event).name
      Enum.filter(deliveries, &(Jason.encode!(&1.document) =~ name))
    end

    defp refute_delivered(event),
      do: assert([] = delivered_about(Events.deliveries(), event))

    # unsigned by us, and signed by each given server, which was not invited
    defp assert_outsiders_get_nothing(url, event, servers) do
      name = Events.fields(event).name
      {status, body} = Events.unsigned_fetch(url)
      refute status == 200 and inspect(body) =~ name, "an unsigned fetch got the event"

      if :mobilizon in servers do
        assert {:error, _} = Events.interact(Events.client(:mobilizon), url)
      end

      if :friendica in servers do
        assert {:error, _} = Events.resolve(Events.client(:friendica), url)
      end
    end
  end
end
