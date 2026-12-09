defmodule Bonfire.Federate.ActivityPub.C2SEventAttendanceTest do
  @moduledoc """
  What an `Event` that a local user posts to their own outbox (C2S) says of taking answers.

  A client such as Lauti usually says nothing of it, which other servers read as "no answers": when the person posting has a default event preset (a setting), Bonfire applies it to an event whose client sends `joinMode: "none"` or none: it fills in `joinMode` and `interactionPolicy.canAttend` before the event goes out, and gives the event the membership (who may attend) the preset names. With no such setting, the event starts as "Ask to attend" (`on_request`: `restricted`, with manual approval for its audience). A `joinMode` or `canAttend` the client did set is kept, and gives the event its membership. An event with an `externalParticipationUrl` is `external`, with no `canAttend`.
  """
  # `@moduletag :federation` comes with this case
  use Bonfire.Federate.ActivityPub.ConnCase, async: false
  use Oban.Testing, repo: Bonfire.Common.Repo

  @content_type "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\""
  @public "https://www.w3.org/ns/activitystreams#Public"

  # native events only exist with `bonfire_gatherings`, which a flavour may not include
  if !Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings),
    do: @moduletag(skip: "needs bonfire_gatherings")

  setup do
    user = fake_user!()

    {:ok, conn: build_conn(), user: user, username: user.character.username}
  end

  defp event_doc(extra \\ %{}) do
    Map.merge(
      %{
        "type" => "Event",
        "name" => "Jazz Night",
        "content" => "Come along",
        "startTime" => "2026-08-21T15:47:13Z",
        "to" => [@public]
      },
      extra
    )
  end

  defp post_doc(conn, user, username, doc) do
    conn
    |> assign(:current_user, user)
    |> put_req_header("content-type", @content_type)
    |> post("#{ActivityPub.Utils.ap_base_url()}/actors/#{username}/outbox", doc)
  end

  defp object_ap_id(conn) do
    case json_response(conn, 201)["object"] do
      %{"id" => id} -> id
      id when is_binary(id) -> id
    end
  end

  # the AP object as stored, which a later fetch of the event returns
  defp stored(conn) do
    {:ok, object} = ActivityPub.Object.get_cached(ap_id: object_ap_id(conn))
    object.data
  end

  # the object of the activity as it goes out: the queued publish job of the activity, which the worker reads from the store and prepares for delivery
  defp sent_object(conn) do
    {:ok, activity} = ActivityPub.Object.get_cached(ap_id: json_response(conn, 201)["id"])

    assert [job] =
             Enum.filter(
               all_enqueued(worker: ActivityPub.Federator.Workers.PublisherWorker),
               &(&1.args["op"] == "publish" and &1.args["activity_id"] == activity.id)
             ),
           "the activity is queued for delivery"

    {:ok, activity} = ActivityPub.Object.get_cached(id: job.args["activity_id"])
    {:ok, out} = ActivityPub.Federator.Transformer.prepare_outgoing(activity.data)
    out["object"]
  end

  # the stored event as an earlier one, from before they were filled in: an Update is merged over the stored object, so what it holds is what the Update has to fill in
  defp without_attendance!(conn) do
    {:ok, object} = ActivityPub.Object.get_cached(ap_id: object_ap_id(conn))
    data = Map.drop(object.data, ["joinMode", "interactionPolicy"])

    {:ok, _} = ActivityPub.Object.update_existing(object.id, %{data: data})
    refute Map.has_key?(stored(conn), "joinMode"), "control: the event holds no joinMode"
  end

  defp can_attend(data), do: get_in(data, ["interactionPolicy", "canAttend"])

  # the person's default event preset, as their settings page sets it
  defp default_preset!(user, key) do
    {:ok, _} =
      Bonfire.Common.Settings.put([:bonfire_gatherings, :default_event_preset], key,
        current_user: user,
        scope: :user
      )

    :ok
  end

  # the event the posted object became
  defp event_of(conn) do
    {:ok, %{pointer_id: id}} = ActivityPub.Object.get_cached(ap_id: object_ap_id(conn))
    Bonfire.Common.Repo.get!(Bonfire.Gatherings.Event, id)
  end

  describe "the default event preset of the person posting" do
    test "when the person has none set, a client that says nothing of answers is sent as `restricted`, with manual approval for the audience, and others have to ask to attend",
         %{conn: conn, user: user, username: username} do
      conn = post_doc(conn, user, username, event_doc())
      assert conn.status == 201

      for data <- [stored(conn), sent_object(conn)] do
        assert data["joinMode"] == "restricted"
        assert can_attend(data) == %{"manualApproval" => [@public]}
      end

      assert Bonfire.Boundaries.Presets.membership_slug(event_of(conn)) == "on_request"
      refute Bonfire.Boundaries.can?(fake_user!(), :join, event_of(conn))
    end

    for {preset, mode, approval, slug} <- [
          {"open", "free", "automaticApproval", "open"},
          {"ask_to_attend", "restricted", "manualApproval", "on_request"}
        ] do
      test "#{preset} is applied to a client's `joinMode: none` or none: #{mode}, #{approval} for the audience, and the event's membership is #{slug}",
           %{conn: conn, user: user, username: username} do
        default_preset!(user, unquote(preset))

        for doc <- [event_doc(), event_doc(%{"joinMode" => "none"})] do
          conn = post_doc(build_conn(), user, username, doc)
          assert conn.status == 201

          for data <- [stored(conn), sent_object(conn)] do
            assert data["joinMode"] == unquote(mode)
            assert can_attend(data) == %{unquote(approval) => [@public]}
          end

          assert Bonfire.Boundaries.Presets.membership_slug(event_of(conn)) == unquote(slug)
        end
      end
    end

    for {preset, slug} <- [{"private", "invite_only"}, {"local_community", "local:members"}] do
      test "#{preset} is applied to a client's none: by invitation, approving only the author (`local:members`) or no one, and the event's membership is #{slug}",
           %{conn: conn, user: user, username: username} do
        default_preset!(user, unquote(preset))

        conn = post_doc(conn, user, username, event_doc())
        assert conn.status == 201

        for data <- [stored(conn), sent_object(conn)] do
          assert data["joinMode"] == "invite"

          if unquote(slug) == "local:members" do
            assert [author] = can_attend(data)["automaticApproval"]
            assert author == data["attributedTo"]
            assert Map.keys(can_attend(data)) == ["automaticApproval"]
          else
            assert can_attend(data) == %{}
          end
        end

        assert Bonfire.Boundaries.Presets.membership_slug(event_of(conn)) == unquote(slug)
      end
    end

    test "a joinMode the client set is kept, and gives the event its membership, whatever the default",
         %{conn: conn, user: user, username: username} do
      default_preset!(user, "open")

      conn = post_doc(conn, user, username, event_doc(%{"joinMode" => "restricted"}))
      assert conn.status == 201

      assert stored(conn)["joinMode"] == "restricted"
      assert can_attend(stored(conn)) == %{"manualApproval" => [@public]}
      assert Bonfire.Boundaries.Presets.membership_slug(event_of(conn)) == "on_request"
    end

    test "an external event is external, whatever the default, with no canAttend",
         %{conn: conn, user: user, username: username} do
      default_preset!(user, "open")

      conn =
        post_doc(
          conn,
          user,
          username,
          event_doc(%{"externalParticipationUrl" => "https://tickets.example/jazz"})
        )

      assert conn.status == 201
      assert stored(conn)["joinMode"] == "external"
      assert can_attend(stored(conn)) == nil
    end
  end

  describe "a Create of an Event" do
    setup %{user: user}, do: default_preset!(user, "open")

    test "with no answers say-so is sent as free to join, with automatic approval for the public",
         %{conn: conn, user: user, username: username} do
      conn = post_doc(conn, user, username, event_doc())
      assert conn.status == 201

      for data <- [stored(conn), sent_object(conn)] do
        assert data["joinMode"] == "free"
        assert can_attend(data) == %{"automaticApproval" => [@public]}
      end
    end

    test "that is not public lets only its own audience attend, not everyone",
         %{conn: conn, user: user, username: username} do
      other = fake_user!()
      {:ok, other_actor} = ActivityPub.Actor.get_cached(pointer: other)

      conn = post_doc(conn, user, username, event_doc(%{"to" => [other_actor.ap_id]}))
      assert conn.status == 201

      for data <- [stored(conn), sent_object(conn)] do
        approval = can_attend(data)["automaticApproval"]

        assert other_actor.ap_id in approval, "got #{inspect(approval)}"
        refute @public in approval, "got #{inspect(approval)}"

        assert Enum.sort(approval) == Enum.sort(List.wrap(data["to"]) ++ List.wrap(data["cc"]))
      end
    end

    test "keeps what the client said of who may reply, and adds the answers to it",
         %{conn: conn, user: user, username: username} do
      conn =
        post_doc(
          conn,
          user,
          username,
          event_doc(%{
            "interactionPolicy" => %{"canReply" => %{"automaticApproval" => [@public]}}
          })
        )

      assert conn.status == 201

      data = stored(conn)
      assert can_attend(data) == %{"automaticApproval" => [@public]}
      assert data["interactionPolicy"]["canReply"] == %{"automaticApproval" => [@public]}
    end

    test "with an externalParticipationUrl is sent as external, with no canAttend",
         %{conn: conn, user: user, username: username} do
      url = "https://tickets.example/jazz"

      conn = post_doc(conn, user, username, event_doc(%{"externalParticipationUrl" => url}))
      assert conn.status == 201

      for data <- [stored(conn), sent_object(conn)] do
        assert data["joinMode"] == "external"
        assert data["externalParticipationUrl"] == url
        assert can_attend(data) == nil
      end
    end

    test "keeps the joinMode the client set", %{conn: conn, user: user, username: username} do
      conn = post_doc(conn, user, username, event_doc(%{"joinMode" => "restricted"}))
      assert conn.status == 201

      for data <- [stored(conn), sent_object(conn)] do
        assert data["joinMode"] == "restricted"
      end
    end

    test "keeps the canAttend the client set", %{conn: conn, user: user, username: username} do
      policy = %{"canAttend" => %{"manualApproval" => [@public]}}

      conn = post_doc(conn, user, username, event_doc(%{"interactionPolicy" => policy}))
      assert conn.status == 201

      for data <- [stored(conn), sent_object(conn)] do
        assert can_attend(data) == %{"manualApproval" => [@public]}
      end
    end
  end

  describe "an Update of an Event" do
    setup %{user: user}, do: default_preset!(user, "open")

    test "that leaves them out gets them too", %{conn: conn, user: user, username: username} do
      created = post_doc(conn, user, username, event_doc())
      assert created.status == 201
      without_attendance!(created)

      # the event as the client sends it back, without what Bonfire had filled in
      updated =
        post_doc(build_conn(), user, username, %{
          "type" => "Update",
          "object" => event_doc(%{"id" => object_ap_id(created), "name" => "Jazz Night 2"})
        })

      assert updated.status == 201

      data = stored(updated)
      assert data["name"] == "Jazz Night 2"
      assert data["joinMode"] == "free"
      assert can_attend(data) == %{"automaticApproval" => [@public]}
    end

    test "with an externalParticipationUrl gets joinMode external", %{
      conn: conn,
      user: user,
      username: username
    } do
      created = post_doc(conn, user, username, event_doc())
      assert created.status == 201
      without_attendance!(created)

      updated =
        post_doc(build_conn(), user, username, %{
          "type" => "Update",
          "object" =>
            event_doc(%{
              "id" => object_ap_id(created),
              "externalParticipationUrl" => "https://tickets.example/jazz"
            })
        })

      assert updated.status == 201

      data = stored(updated)
      assert data["joinMode"] == "external"
      assert can_attend(data) == nil
    end

    test "keeps the joinMode the client set", %{conn: conn, user: user, username: username} do
      created = post_doc(conn, user, username, event_doc())
      assert created.status == 201

      updated =
        post_doc(build_conn(), user, username, %{
          "type" => "Update",
          "object" => event_doc(%{"id" => object_ap_id(created), "joinMode" => "restricted"})
        })

      assert updated.status == 201
      assert stored(updated)["joinMode"] == "restricted"
    end
  end
end
