defmodule Bonfire.Federate.ActivityPub.IncomingHeldObjectNotRecreatedTest do
  @moduledoc """
  An activity that no module handles by its own type, and that names an object we already hold, is refused and its job cancelled, rather than handed to the object type's module to publish the object a second time.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  @moduletag :backend

  import Tesla.Mock

  alias ActivityPub.Federator.Workers.ReceiverWorker

  @public "https://www.w3.org/ns/activitystreams#Public"
  @author "https://held.local/users/author"

  setup do
    mock_global(fn
      %{method: :get, url: @author} ->
        json(Simulate.actor_json(@author, "author"))

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    %{n: System.unique_integer([:positive])}
  end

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

  defp note_id(n), do: "#{@author}/notes/#{n}"

  defp note(n) do
    %{
      "id" => note_id(n),
      "type" => "Note",
      "attributedTo" => @author,
      "content" => "held content #{n}",
      "to" => [@public],
      "published" => DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  defp create(n) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{note_id(n)}/activity",
      "type" => "Create",
      "actor" => @author,
      "to" => [@public],
      "object" => note(n)
    }
  end

  defp unhandled(type, object, n) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{@author}/activities/#{type}-#{n}",
      "type" => type,
      "actor" => @author,
      "to" => [@public],
      "object" => object
    }
  end

  defp held_note(n) do
    {:ok, ap_object} = ActivityPub.Object.get_cached(ap_id: note_id(n))
    assert is_binary(ap_object.pointer_id)
    ap_object.pointer_id
  end

  defp post_count(n) do
    import Ecto.Query

    from(p in Bonfire.Data.Social.PostContent, where: p.html_body == ^"held content #{n}")
    |> repo().aggregate(:count)
  end

  test "control: a Create of a new Note is received and the post exists", %{n: n} do
    assert {:ok, _} = ReceiverWorker.perform(job(create(n)))
    assert {:ok, post} = Bonfire.Posts.read(held_note(n), skip_boundary_check: true)
    assert post.id == held_note(n)
    assert post_count(n) == 1
  end

  test "an activity of a type nothing handles, naming a Note we hold, is cancelled and nothing is published again",
       %{n: n} do
    assert {:ok, _} = ReceiverWorker.perform(job(create(n)))
    pointer_id = held_note(n)

    assert {:cancel, {:unknown_resource, reason}} =
             ReceiverWorker.perform(job(unhandled("Read", note_id(n), n)))

    assert reason =~ "Read"
    assert reason =~ note_id(n)
    assert held_note(n) == pointer_id
    assert post_count(n) == 1
  end

  test "the same activity naming a Note we do not hold is handled as before, by the Note's module",
       %{
         n: n
       } do
    assert {:ok, %{data: %{"type" => "Read"}}} =
             ReceiverWorker.perform(job(unhandled("Read", note(n), n)))

    assert post_count(n) == 1
  end
end
