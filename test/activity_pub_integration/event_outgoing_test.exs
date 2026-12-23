# native events only exist with `bonfire_gatherings`, which a flavour may not include (its structs then do not compile)
if Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings) do
  defmodule Bonfire.Federate.ActivityPub.EventOutgoingTest do
    @moduledoc """
    What an event made here (with the composer, not posted by a client over C2S) sends out: the FEP-8a8e `Event` it builds, who its `Create` goes to, the `Update` of an edit and the `Delete` of its removal, and that reading what it sends gives back the same event.
    """
    use Bonfire.Federate.ActivityPub.DataCase, async: false
    use Oban.Testing, repo: Bonfire.Common.Repo
    import Tesla.Mock

    alias Bonfire.Common.Repo
    alias Bonfire.Federate.ActivityPub.Outgoing
    alias Bonfire.Gatherings.Event
    alias Bonfire.Gatherings.Events
    alias ActivityPub.Federator.APPublisher
    alias ActivityPub.Federator.Workers.PublisherWorker

    # a follower, who is also the remote author of the event read back
    @follower "https://mocked.local/users/karen"
    # a follower who is not mentioned
    @other_follower "https://other.local/users/dave"
    # someone who does not follow the author, mentioned in the event
    @mentioned "https://third.local/users/sam"
    @public "https://www.w3.org/ns/activitystreams#Public"
    @begin ~U[2030-06-01 18:00:00Z]
    @end_ ~U[2030-06-01 23:00:00Z]

    setup do
      Process.put(:federating, true)

      # `.local` is not a known TLD, so a mention of someone on a `.local` host is not parsed unless domain validation is off
      previous = System.get_env("SKIP_LINK_DOMAINS_VALIDATION")
      System.put_env("SKIP_LINK_DOMAINS_VALIDATION", "1")

      on_exit(fn ->
        if previous,
          do: System.put_env("SKIP_LINK_DOMAINS_VALIDATION", previous),
          else: System.delete_env("SKIP_LINK_DOMAINS_VALIDATION")
      end)

      mock(fn
        %{method: :get, url: @follower} ->
          json(Simulate.actor_json(@follower))

        %{method: :get, url: @other_follower} ->
          json(Simulate.actor_json(@other_follower))

        %{method: :get, url: @mentioned} ->
          json(Simulate.actor_json(@mentioned, "sam"))

        # so the mention in the event resolves to that actor
        %{method: :get, url: "https://third.local/.well-known/webfinger" <> _} ->
          json(Simulate.webfingered("sam", @mentioned))

        %{method: :get} ->
          %Tesla.Env{status: 404, body: ""}
      end)

      me = fake_user!()
      {:ok, me_actor} = ActivityPub.Federator.Adapter.get_actor_by_id(me.id)

      {:ok, follower_actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @follower)
      {:ok, other_follower_actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @other_follower)
      {:ok, _} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @mentioned)
      {:ok, mentioned} = Bonfire.Me.Users.by_ap_id(@mentioned)

      follow!(follower_actor, me_actor)
      follow!(other_follower_actor, me_actor)

      {:ok, me: me, me_actor: me_actor, mentioned: mentioned}
    end

    defp follow!(follower_actor, followed_actor) do
      {:ok, follow_activity} =
        ActivityPub.follow(%{actor: follower_actor, object: followed_actor, local: false})

      {:ok, _} = Bonfire.Federate.ActivityPub.Incoming.receive_activity(follow_activity)
    end

    defp event_attrs(extra \\ %{}) do
      Map.merge(
        %{
          post_content: %{
            name: "Garden party",
            summary: "Bring snacks",
            html_body: "<p>Come along</p>"
          },
          time_span: %{has_beginning: @begin, has_end: @end_, timezone: "Europe/Paris"}
        },
        extra
      )
    end

    # `membership` is who may attend, a slug of the membership dimension, which what the event says of taking answers is read from
    defp create!(user, attrs \\ event_attrs(), boundary \\ "public", membership \\ "open") do
      assert {:ok, event} =
               Events.create(
                 current_user: user,
                 event_attrs: attrs,
                 boundary: boundary,
                 membership: membership
               )

      event
    end

    # the AP activity the event's creation made, and the object it carries
    defp activity!(event), do: Outgoing.ap_activity!(event)
    defp object!(event), do: activity!(event).object.data

    defp datetime!(iso) do
      assert {:ok, datetime, _} = DateTime.from_iso8601(iso)
      datetime
    end

    # the geocoder answers with a point, so a place given as an address has coordinates, and nothing asks the network
    defp stub_geocoder do
      :meck.new(Bonfire.Geolocate.Geocode, [:passthrough, :no_link])
      on_exit(fn -> :meck.unload(Bonfire.Geolocate.Geocode) end)

      :meck.expect(Bonfire.Geolocate.Geocode, :coordinates, fn _query ->
        {:ok, %{lat: 45.07, lon: 7.69}}
      end)
    end

    defp place_attrs(extra \\ %{}) do
      event_attrs(
        Map.merge(
          %{
            place: %{name: "Garden Hall", mappable_address: "Via Roma 1, Torino"},
            extra_info: %{info: %{"online_address" => "https://meet.example.com/garden"}}
          },
          extra
        )
      )
    end

    # every activity queued for delivery, as stored
    defp queued_activities do
      for job <- all_enqueued(worker: PublisherWorker),
          job.args["op"] == "publish",
          {:ok, activity} = ActivityPub.Object.get_cached(id: job.args["activity_id"]),
          do: activity
    end

    defp queued_of_type(type, event) do
      ap_id = ActivityPub.Object.get_cached!(pointer: event.id).data["id"]

      Enum.filter(queued_activities(), fn activity ->
        activity.data["type"] == type and
          ActivityPub.Object.get_ap_id(activity.data["object"]) == ap_id
      end)
    end

    defp hosts_delivered_to(actor, activity) do
      actor
      |> APPublisher.prepare_publish_params(activity)
      |> Enum.map(&URI.parse(&1.inbox).host)
      |> Enum.uniq()
    end

    defp host(ap_id), do: URI.parse(ap_id).host

    # the image of a new event as it is in the JSON delivered to followers. Uploaded as the composer does, with the file's name not kept in the metadata
    defp delivered_image(me, me_actor, metadata) do
      {:ok, image} =
        Bonfire.Files.upload(
          Bonfire.Files.ImageUploader,
          me,
          Bonfire.Files.Simulation.image_file(),
          %{client_name: "holiday photo.png", metadata: metadata}
        )

      event = create!(me, event_attrs(%{uploaded_media: [image]}))

      assert [%{json: json} | _] = APPublisher.prepare_publish_params(me_actor, activity!(event))
      assert %{"object" => %{"attachment" => [attachment]}} = Jason.decode!(json)

      attachment
    end

    describe "the Event a composer event sends" do
      setup do
        stub_geocoder()
        :ok
      end

      test "has its dates, timezone, places, links and who may attend", %{
        me: me,
        me_actor: me_actor
      } do
        event = create!(me, place_attrs())

        assert %{"type" => "Create"} = activity!(event).data

        data = object!(event)

        assert data["type"] == "Event"
        assert data["id"] == Bonfire.Common.URIs.canonical_url(event, preload_if_needed: true)
        assert data["attributedTo"] == me_actor.ap_id
        assert data["name"] == "Garden party"
        assert data["summary"] == "Bring snacks"
        assert data["content"] =~ "Come along"

        assert DateTime.compare(datetime!(data["startTime"]), @begin) == :eq
        assert DateTime.compare(datetime!(data["endTime"]), @end_) == :eq
        assert data["timezone"] == "Europe/Paris"

        assert [
                 %{
                   "type" => "Place",
                   "name" => "Garden Hall",
                   "address" => "Via Roma 1, Torino",
                   "latitude" => lat,
                   "longitude" => long
                 },
                 %{"type" => "VirtualLocation", "url" => "https://meet.example.com/garden"}
               ] = data["location"]

        assert_in_delta lat, 45.07, 0.001
        assert_in_delta long, 7.69, 0.001

        # anyone may attend, and what the shared policy says of who may reply is kept
        assert data["joinMode"] == "free"
        assert @public in data["interactionPolicy"]["canAttend"]["automaticApproval"]
        assert is_map(data["interactionPolicy"]["canReply"])
        refute Map.has_key?(data, "externalParticipationUrl")

        assert @public in List.wrap(data["to"])
      end

      # Mobilizon drops an attached image whose `name` is not a string, and others read `name` out as the alt text, so with none it is empty rather than a file name
      test "delivers an image that has no alt text or caption with an empty name", %{
        me: me,
        me_actor: me_actor
      } do
        assert %{"type" => "Image", "name" => ""} = delivered_image(me, me_actor, %{})
      end

      test "delivers an image's alt text as its name", %{me: me, me_actor: me_actor} do
        assert %{"type" => "Image", "name" => "A photo of the hall"} =
                 delivered_image(me, me_actor, %{"alt" => "A photo of the hall"})
      end

      test "says how it takes answers from who may attend it: `open` is free to join, with automatic approval for its audience",
           %{me: me} do
        data = object!(create!(me, event_attrs(), "public", "open"))

        assert data["joinMode"] == "free"
        assert data["interactionPolicy"]["canAttend"] == %{"automaticApproval" => [@public]}
      end

      test "says how it takes answers from who may attend it: `on_request` is restricted, with manual approval for its audience",
           %{me: me} do
        data = object!(create!(me, event_attrs(), "public", "on_request"))

        assert data["joinMode"] == "restricted"
        assert data["interactionPolicy"]["canAttend"] == %{"manualApproval" => [@public]}
      end

      # an event only invited people or local people may attend is not sent to anyone, so what it would say is read from the document builder
      test "what an event says of taking answers, from who may attend it: `invite_only` is by invitation, with no one approved, and `local:members` approves only its author" do
        data = Events.with_attendance(%{"to" => [@public]}, "invite_only")

        assert data["joinMode"] == "invite"
        assert data["interactionPolicy"]["canAttend"] == %{}

        data =
          Events.with_attendance(
            %{"to" => [@public], "attributedTo" => "https://me.local/users/me"},
            "local:members"
          )

        assert data["joinMode"] == "invite"

        assert data["interactionPolicy"]["canAttend"] ==
                 %{"automaticApproval" => ["https://me.local/users/me"]}

        assert %{"joinMode" => "restricted", "interactionPolicy" => %{"canAttend" => approval}} =
                 Events.with_attendance(%{"to" => [@mentioned]}, "on_request")

        assert approval == %{"manualApproval" => [@mentioned]}

        assert Events.with_attendance(
                 %{"externalParticipationUrl" => "https://t.example"},
                 "open"
               ) ==
                 %{"externalParticipationUrl" => "https://t.example", "joinMode" => "external"}
      end

      test "a `local:members` event federates as `invite`, approving only its author", %{
        me: me,
        me_actor: me_actor
      } do
        # public, as an event only local people see is not sent to anyone
        data = object!(create!(me, event_attrs(), "public", "local:members"))

        assert data["joinMode"] == "invite"

        assert data["interactionPolicy"]["canAttend"] == %{
                 "automaticApproval" => [me_actor.ap_id]
               }
      end

      test "the membership is applied to the event before it is sent, and is the event's own", %{
        me: me
      } do
        event = create!(me, event_attrs(), "public", "on_request")

        assert Bonfire.Boundaries.Presets.membership_slug(event) == "on_request"
        refute Bonfire.Boundaries.can?(fake_user!(), :join, event)
      end

      test "with an external participation URL is `external`, with no canAttend", %{me: me} do
        url = "https://tickets.example.com/garden"

        event =
          create!(me, event_attrs(%{extra_info: %{info: %{"external_participation_url" => url}}}))

        data = object!(event)

        assert data["externalParticipationUrl"] == url
        assert data["joinMode"] == "external"
        assert data["interactionPolicy"]["canAttend"] == nil
        assert is_map(data["interactionPolicy"]["canReply"])

        # no place and no online address: no location, rather than an empty one
        refute Map.has_key?(data, "location")
      end

      test "read as a remote event gives the same event", %{me: me} do
        url = "https://tickets.example.com/garden"

        event =
          create!(
            me,
            place_attrs(%{
              extra_info: %{
                info: %{
                  "online_address" => "https://meet.example.com/garden",
                  "external_participation_url" => url
                }
              }
            })
          )

        sent =
          object!(event)
          |> Map.merge(%{
            "id" => "https://mocked.local/events/#{Needle.UID.generate()}",
            "attributedTo" => @follower
          })
          |> Map.drop(["cc"])

        assert {:ok, data} =
                 ActivityPub.Federator.Transformer.handle_incoming(%{
                   "@context" => "https://www.w3.org/ns/activitystreams",
                   "type" => "Create",
                   "id" => "#{sent["id"]}/create",
                   "actor" => @follower,
                   "to" => [@public],
                   "object" => sent
                 })

        assert {:ok, %Event{id: id}} =
                 Bonfire.Federate.ActivityPub.Incoming.receive_activity(data)

        read =
          Repo.get!(Event, id)
          |> Repo.preload([
            :post_content,
            :time_span,
            :extra_info,
            primary_geolocation: :geolocation
          ])

        assert read.post_content.name == "Garden party"
        assert DateTime.compare(read.time_span.has_beginning, @begin) == :eq
        assert DateTime.compare(read.time_span.has_end, @end_) == :eq
        assert read.time_span.timezone == "Europe/Paris"

        assert %{name: "Garden Hall"} = geo = read.primary_geolocation.geolocation

        assert %{lat: lat, long: long} = Bonfire.Geolocate.Geolocations.populate_coordinates(geo)
        assert_in_delta lat, 45.07, 0.001
        assert_in_delta long, 7.69, 0.001

        assert read.extra_info.info["online_address"] == "https://meet.example.com/garden"
        assert read.extra_info.info["external_participation_url"] == url
      end
    end

    describe "a composer event's Create" do
      test "is queued once, for a public event, and reaches every follower", %{
        me: me,
        me_actor: me_actor
      } do
        event = create!(me)

        assert %{data: %{"type" => "Create"}} = activity = activity!(event)
        assert @public in List.wrap(activity.data["to"])

        assert [queued] = queued_of_type("Create", event)
        assert queued.id == activity.id

        hosts = hosts_delivered_to(me_actor, activity)
        assert host(@follower) in hosts, "got #{inspect(hosts)}"
        assert host(@other_follower) in hosts, "got #{inspect(hosts)}"
      end

      test "of a mentions-only event goes to who it mentions, and no follower", %{
        me: me,
        me_actor: me_actor,
        mentioned: mentioned
      } do
        event =
          create!(
            me,
            event_attrs(%{
              post_content: %{name: "Secret", html_body: "come @#{mentioned.character.username}"}
            }),
            "mentions"
          )

        assert %{data: %{"type" => "Create"}} = activity = activity!(event)
        refute @public in List.wrap(activity.data["to"]), "got #{inspect(activity.data["to"])}"

        # only its own audience may attend: who it is addressed to, not everyone
        object = activity.object.data
        approval = object["interactionPolicy"]["canAttend"]["automaticApproval"]
        assert @mentioned in approval, "got #{inspect(approval)}"
        refute @public in approval, "got #{inspect(approval)}"

        assert Enum.sort(approval) ==
                 Enum.sort(List.wrap(object["to"]) ++ List.wrap(object["cc"]))

        hosts = hosts_delivered_to(me_actor, activity)
        assert host(@mentioned) in hosts, "got #{inspect(hosts)}"
        refute host(@follower) in hosts, "got #{inspect(hosts)}"
        refute host(@other_follower) in hosts, "got #{inspect(hosts)}"
      end
    end

    describe "editing a composer event" do
      test "sends an Update with the new time and place", %{me: me} do
        event = create!(me, place_attrs())
        geo = Bonfire.Geolocate.Simulate.fake_geolocation!(me)
        later = ~U[2030-07-02 19:00:00Z]

        assert {:ok, _} =
                 Events.update(me, event, %{
                   time_span: %{
                     has_beginning: later,
                     has_end: DateTime.add(later, 3, :hour),
                     timezone: "Europe/Paris"
                   },
                   primary_geolocation: %{geolocation_id: geo.id}
                 })

        assert [%{data: update_data}] = queued_of_type("Update", event)
        assert update_data["type"] == "Update"

        assert {:ok, %{"object" => object}} =
                 ActivityPub.Federator.Transformer.prepare_outgoing(update_data)

        assert object["type"] == "Event"
        assert object["id"] == object!(event)["id"]
        assert DateTime.compare(datetime!(object["startTime"]), later) == :eq
        # the new place, and the online address the edit left as it was
        assert [%{"type" => "Place", "name" => name}, %{"type" => "VirtualLocation"}] =
                 object["location"]

        assert name == geo.name
      end

      # the "Edit" action of an event's menu saves through `PostContents.edit/4`, as for a post
      test "of its title and text sends an Update that is still the whole Event", %{
        me: me,
        me_actor: me_actor
      } do
        stub_geocoder()
        event = create!(me, place_attrs(), "public", "on_request")
        created = object!(event)

        assert {:ok, _} =
                 Bonfire.Social.PostContents.edit(me, event.id, %{
                   name: "Winter party",
                   html_body: "<p>Bring a blanket</p>"
                 })

        assert [update] = queued_of_type("Update", event)
        assert [%{json: json} | _] = APPublisher.prepare_publish_params(me_actor, update)
        assert %{"type" => "Update", "object" => object} = Jason.decode!(json)

        assert object["type"] == "Event"
        assert object["id"] == created["id"]
        assert object["name"] == "Winter party"
        assert object["content"] =~ "Bring a blanket"
        refute object["content"] =~ "Come along"

        assert DateTime.compare(datetime!(object["startTime"]), @begin) == :eq
        assert DateTime.compare(datetime!(object["endTime"]), @end_) == :eq

        assert [%{"type" => "Place", "name" => "Garden Hall"}, %{"type" => "VirtualLocation"}] =
                 object["location"]

        assert object["joinMode"] == "restricted"
        assert object["interactionPolicy"]["canAttend"] == %{"manualApproval" => [@public]}

        for key <- ["summary", "timezone", "location", "attributedTo"] do
          assert object[key] == created[key], "#{key} changed: #{inspect(object[key])}"
        end
      end
    end

    describe "deleting a composer event" do
      test "sends a Delete to the followers", %{me: me, me_actor: me_actor} do
        event = create!(me)
        %{data: %{"id" => ap_id}} = ActivityPub.Object.get_cached!(pointer: event.id)

        assert {:ok, _} = Bonfire.Social.Objects.delete(event, current_user: me)

        assert %{} = delete = ActivityPub.Object.get_activity_for_object_ap_id(ap_id, "Delete")
        assert @public in List.wrap(delete.data["to"])

        hosts = hosts_delivered_to(me_actor, delete)
        assert host(@follower) in hosts, "got #{inspect(hosts)}"
      end
    end
  end
end
