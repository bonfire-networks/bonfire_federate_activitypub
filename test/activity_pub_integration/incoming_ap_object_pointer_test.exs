defmodule Bonfire.Federate.ActivityPub.IncomingApObjectPointerTest do
  @moduledoc """
  Only one `ap_object` row can hold a local object's `pointer_id` (a unique index), and for a post that is the object's own row, not its `Create`'s. Something that arrives again must not try to give a second row the same pointer, and a `Create` of an object the adapter already has is not handed to it again.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  use Repatch.ExUnit
  @moduletag :backend

  import Tesla.Mock

  alias ActivityPub.Federator.Fetcher
  alias ActivityPub.Federator.Workers.ReceiverWorker

  @public "https://www.w3.org/ns/activitystreams#Public"
  @author "https://pointer.local/users/author"
  @notes "https://pointer.local/notes/"
  @group "https://pointer.local/c/group"
  @moderators "#{@group}/moderators"

  setup do
    mock_global(fn
      %{method: :get, url: @author} ->
        json(Simulate.actor_json(@author, "author"))

      %{method: :get, url: @group} ->
        json(
          Simulate.actor_json(@group, "group", %{"type" => "Group", "attributedTo" => @moderators})
        )

      %{method: :get, url: @moderators} ->
        json(%{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => @moderators,
          "type" => "OrderedCollection",
          "orderedItems" => [@author]
        })

      %{method: :get, url: @notes <> n} ->
        json(Map.put(note(n), "@context", "https://www.w3.org/ns/activitystreams"))

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    # sends the test a message for each query the database refuses for breaking a unique constraint, whether or not the code that ran it recovers
    handler = "unique-violations-#{System.unique_integer()}"

    :telemetry.attach(
      handler,
      EctoSparkles.Log.query_event(repo()),
      &__MODULE__.report_violation/4,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    %{n: System.unique_integer([:positive])}
  end

  def report_violation(
        _event,
        _measurements,
        %{result: {:error, %{postgres: postgres}}},
        test_pid
      ) do
    if postgres[:code] == :unique_violation,
      do: send(test_pid, {:unique_violation, postgres[:constraint]})
  end

  def report_violation(_event, _measurements, _metadata, _test_pid), do: :ok

  defp job(received) do
    %Oban.Job{
      attempt: 1,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => received,
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => received["actor"]
      }
    }
  end

  defp note(n) do
    %{
      "id" => "#{@notes}#{n}",
      "type" => "Note",
      "attributedTo" => @author,
      "content" => "pointer content #{n}",
      "to" => [@public],
      "published" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  defp activity(type, id, object, extra \\ %{}) do
    Map.merge(
      %{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "#{@author}/activities/#{id}",
        "type" => type,
        "actor" => @author,
        "to" => [@public],
        "object" => object
      },
      extra
    )
  end

  defp ap_object(ap_id) do
    {:ok, object} = ActivityPub.Object.get_cached(ap_id: ap_id)
    object
  end

  defp assert_note_keeps_pointer(n, create_id) do
    note_row = ap_object("#{@notes}#{n}")
    assert is_binary(note_row.pointer_id)
    assert {:ok, _} = Bonfire.Posts.read(note_row.pointer_id, skip_boundary_check: true)
    assert is_nil(ap_object(create_id).pointer_id)
  end

  # from here on, sends the test a message for each activity handed to the adapter, which still handles it
  defp watch_adapter do
    test_pid = self()

    Repatch.patch(Bonfire.Federate.ActivityPub.Adapter, :handle_activity, [mode: :shared], fn
      activity ->
        send(test_pid, {:handed_over, activity.data["id"]})
        Repatch.real(Bonfire.Federate.ActivityPub.Adapter.handle_activity(activity))
    end)
  end

  # the result of a repeated `Create` still leads a caller to the post
  defp assert_gives_post(result, pointer_id) do
    assert {:ok, %{pointer_id: ^pointer_id}} = result

    assert {:ok, %{id: ^pointer_id}} =
             Bonfire.Federate.ActivityPub.AdapterUtils.return_pointable(result)
  end

  test "a Create delivered twice is handed to the adapter once", %{n: n} do
    create = activity("Create", "create-#{n}", note(n))
    create_id = create["id"]
    watch_adapter()

    assert {:ok, _} = ReceiverWorker.perform(job(create))
    assert_received {:handed_over, ^create_id}
    pointer_id = ap_object("#{@notes}#{n}").pointer_id

    result = ReceiverWorker.perform(job(create))

    refute_received {:handed_over, _}
    assert_gives_post(result, pointer_id)
  end

  test "a Create delivered after its Note was fetched is not handed to the adapter", %{n: n} do
    assert {:ok, _} = Fetcher.fetch_object_from_id("#{@notes}#{n}")
    pointer_id = ap_object("#{@notes}#{n}").pointer_id
    watch_adapter()

    result = ReceiverWorker.perform(job(activity("Create", "create-#{n}", note(n))))

    refute_received {:handed_over, _}
    assert_gives_post(result, pointer_id)
  end

  test "a Create sent again with newer content updates the stored Note", %{n: n} do
    create = activity("Create", "create-#{n}", note(n))
    assert {:ok, _} = ReceiverWorker.perform(job(create))
    pointer_id = ap_object("#{@notes}#{n}").pointer_id
    watch_adapter()

    newer =
      DateTime.utc_now()
      |> DateTime.add(60)
      |> DateTime.truncate(:second)
      |> DateTime.to_iso8601()

    edited =
      Map.merge(create["object"], %{"content" => "edited content #{n}", "updated" => newer})

    result = ReceiverWorker.perform(job(Map.put(create, "object", edited)))

    note_row = ap_object("#{@notes}#{n}")
    assert note_row.data["content"] =~ "edited content #{n}"
    assert note_row.pointer_id == pointer_id
    refute_received {:handed_over, _}
    assert_gives_post(result, pointer_id)
  end

  test "a Create we hold whose Note's row has no pointer is handed to the adapter and linked",
       %{n: n} do
    create = activity("Create", "create-#{n}", note(n))
    create_id = create["id"]
    assert {:ok, _} = ReceiverWorker.perform(job(create))
    note_row = ap_object("#{@notes}#{n}")
    assert {:ok, _} = ActivityPub.Object.update_existing(note_row.id, %{pointer_id: nil})
    assert is_nil(ap_object("#{@notes}#{n}").pointer_id)
    watch_adapter()

    assert {:ok, _} = ReceiverWorker.perform(job(create))

    assert_received {:handed_over, ^create_id}
    assert ap_object("#{@notes}#{n}").pointer_id == note_row.pointer_id
  end

  test "a Create we hold whose Note's row was pruned is handed to the adapter and linked",
       %{n: n} do
    create = activity("Create", "create-#{n}", note(n))
    create_id = create["id"]
    assert {:ok, _} = ReceiverWorker.perform(job(create))
    note_row = ap_object("#{@notes}#{n}")
    assert {:ok, _} = ActivityPub.Object.hard_delete(note_row)
    assert {:error, :not_found} = ActivityPub.Object.get_cached(ap_id: "#{@notes}#{n}")
    watch_adapter()

    assert {:ok, _} = ReceiverWorker.perform(job(create))

    assert_received {:handed_over, ^create_id}
    # with no row for the Note, its `Create`'s row is what holds the pointer
    assert ap_object(create_id).pointer_id == note_row.pointer_id
  end

  test "a Note fetched after its pruned Create arrived again takes the pointer back from the Create's row",
       %{n: n} do
    # so the lookups below also check that both rows and the lookup by pointer are refreshed in the cache
    Process.put(:activity_pub_enable_cache, true)
    create = activity("Create", "create-#{n}", note(n))
    assert {:ok, _} = ReceiverWorker.perform(job(create))
    note_row = ap_object("#{@notes}#{n}")
    pointer_id = note_row.pointer_id
    assert {:ok, _} = ActivityPub.Object.hard_delete(note_row)
    assert {:ok, _} = ReceiverWorker.perform(job(create))
    assert ap_object(create["id"]).pointer_id == pointer_id
    create_row_id = ap_object(create["id"]).id
    assert {:ok, %{id: ^create_row_id}} = ActivityPub.Object.get_cached(pointer: pointer_id)
    posts = repo().aggregate(Bonfire.Data.Social.PostContent, :count)

    assert {:ok, _} = Fetcher.fetch_object_from_id("#{@notes}#{n}")

    refute_received {:unique_violation, _}
    assert repo().aggregate(Bonfire.Data.Social.PostContent, :count) == posts
    assert_note_keeps_pointer(n, create["id"])
    assert ap_object("#{@notes}#{n}").pointer_id == pointer_id

    assert {:ok, %{data: %{"id" => by_pointer}}} =
             ActivityPub.Object.get_cached(pointer: pointer_id)

    assert by_pointer == "#{@notes}#{n}"
  end

  test "a fetched Note does not take its pointer from the Create of another object", %{n: n} do
    create = activity("Create", "create-#{n}", note(n))
    assert {:ok, _} = ReceiverWorker.perform(job(create))
    note_row = ap_object("#{@notes}#{n}")
    other = activity("Create", "create-other-#{n}", note("#{n}-other"))
    assert {:ok, _} = ReceiverWorker.perform(job(other))
    assert {:ok, _} = ActivityPub.Object.hard_delete(note_row)

    assert {:ok, _} =
             ActivityPub.Object.update_existing(ap_object(other["id"]).id, %{
               pointer_id: note_row.pointer_id
             })

    assert {:ok, _} = Fetcher.fetch_object_from_id("#{@notes}#{n}")

    refute_received {:unique_violation, _}
    assert ap_object(other["id"]).pointer_id == note_row.pointer_id
    assert is_nil(ap_object("#{@notes}#{n}").pointer_id)
  end

  test "a Create delivered twice leaves the pointer with the Note's row", %{n: n} do
    create = activity("Create", "create-#{n}", note(n))

    assert {:ok, _} = ReceiverWorker.perform(job(create))
    pointer_id = ap_object("#{@notes}#{n}").pointer_id

    assert {:ok, _} = ReceiverWorker.perform(job(create))

    refute_received {:unique_violation, _}
    assert_note_keeps_pointer(n, create["id"])
    assert ap_object("#{@notes}#{n}").pointer_id == pointer_id
  end

  test "a Create delivered after its Note was fetched leaves the pointer with the Note's row",
       %{n: n} do
    assert {:ok, _} = Fetcher.fetch_object_from_id("#{@notes}#{n}")
    pointer_id = ap_object("#{@notes}#{n}").pointer_id
    assert is_binary(pointer_id)

    assert {:ok, _} = ReceiverWorker.perform(job(activity("Create", "create-#{n}", note(n))))

    refute_received {:unique_violation, _}
    assert ap_object("#{@notes}#{n}").pointer_id == pointer_id
  end

  test "an activity other than a Create that brings a new Note leaves the pointer with the Note's row",
       %{n: n} do
    read = activity("Read", "read-#{n}", note(n))

    assert {:ok, _} = ReceiverWorker.perform(job(read))

    refute_received {:unique_violation, _}
    assert_note_keeps_pointer(n, read["id"])
  end

  test "a group's Add to its moderators leaves the pointer with the group's row", %{n: n} do
    assert {:ok, group} =
             Bonfire.Federate.ActivityPub.Adapter.maybe_create_remote_actor(%{"id" => @group})

    add =
      activity("Add", "add-#{n}", @author, %{
        "id" => "#{@group}/activities/add-#{n}",
        "actor" => @group,
        "target" => @moderators,
        "cc" => [@group]
      })

    assert {:ok, _} = ReceiverWorker.perform(job(add))

    refute_received {:unique_violation, _}
    assert ap_object(@group).pointer_id == group.id
    assert is_nil(ap_object(add["id"]).pointer_id)
  end
end
