defmodule Bonfire.Federate.ActivityPub.UnhandledActivityCancelTest do
  @moduledoc """
  An incoming activity that no module handles will not be handled on a retry either, so its job is cancelled with a readable reason instead of being retried and shown as an inspected error tuple.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  @moduletag :backend

  import Tesla.Mock

  alias ActivityPub.Federator.Workers.ReceiverWorker

  @public "https://www.w3.org/ns/activitystreams#Public"
  @author "https://unhandled.local/users/author"
  @fallback_key [
    :bonfire_federate_activitypub,
    Bonfire.Federate.ActivityPub.Incoming,
    :federation_fallback_module
  ]

  setup do
    mock_global(fn
      %{method: :get, url: @author} ->
        json(Simulate.actor_json(@author, "author"))

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    :ok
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

  defp create(object_type, suffix) do
    id = "#{@author}/things/#{suffix}"

    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{id}/activity",
      "type" => "Create",
      "actor" => @author,
      "to" => [@public],
      "object" => %{
        "id" => id,
        "type" => object_type,
        "attributedTo" => @author,
        "content" => "some text",
        "to" => [@public],
        "published" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
    }
  end

  test "control: a Note is handled" do
    assert {:ok, _} = ReceiverWorker.perform(job(create("Note", "control-note")))
  end

  test "control: with the fallback module, an unknown type is kept as an APActivity" do
    assert {:ok, _} = ReceiverWorker.perform(job(create("CustomType", "with-fallback")))
  end

  describe "without the fallback module" do
    setup do
      Process.put(@fallback_key, false)
      on_exit(fn -> Process.delete(@fallback_key) end)
      :ok
    end

    test "an object type nothing handles cancels the job, naming the type" do
      assert {:cancel, {:unknown_resource, reason}} =
               ReceiverWorker.perform(job(create("CustomType", "unhandled")))

      assert reason =~ "CustomType"
    end

    test "a handled type still succeeds" do
      assert {:ok, _} = ReceiverWorker.perform(job(create("Note", "still-note")))
    end
  end
end
