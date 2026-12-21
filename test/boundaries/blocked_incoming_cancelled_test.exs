defmodule Bonfire.Federate.ActivityPub.BlockedIncomingCancelledTest do
  @moduledoc """
  An incoming activity that our boundaries refuse because its actor or instance is blocked is a refusal a retry won't change, so its job ends as cancelled with a reason that says what refused it, not as an error that is retried and reported.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  @moduletag :backend

  import Tesla.Mock

  alias ActivityPub.Federator.Workers.ReceiverWorker
  alias Bonfire.Federate.ActivityPub.Instances

  @public "https://www.w3.org/ns/activitystreams#Public"
  @remote_actor "https://silenced.local/users/poster"

  setup do
    mock_global(fn
      %{method: :get, url: @remote_actor} ->
        json(Simulate.actor_json(@remote_actor, "poster"))

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    Process.put(:federating, true)
    :ok
  end

  defp job do
    n = System.unique_integer([:positive])
    note_id = "#{@remote_actor}/notes/#{n}"

    %Oban.Job{
      attempt: 1,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => %{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => note_id <> "/activity",
          "type" => "Create",
          "actor" => @remote_actor,
          "to" => [@public],
          "object" => %{
            "id" => note_id,
            "type" => "Note",
            "attributedTo" => @remote_actor,
            "content" => "<p>from a silenced instance</p>",
            "to" => [@public],
            "published" => DateTime.utc_now() |> DateTime.to_iso8601()
          }
        },
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => @remote_actor
      }
    }
  end

  test "control: a public post from an instance that is not blocked is stored" do
    assert {:ok, _} = ReceiverWorker.perform(job())
  end

  test "a public post from an instance silenced instance-wide is cancelled with a reason" do
    # the poster is known here already, as is usual for a host that was silenced later
    {:ok, _actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
    {:ok, peer} = Instances.get_or_create(@remote_actor)

    assert {:ok, _} =
             Bonfire.Boundaries.Blocks.block(peer, :silence,
               scope: :instance_wide,
               skip_boundary_check: true
             )

    assert {:cancel, {:rejected, reason}} = ReceiverWorker.perform(job())
    assert is_binary(reason)
    assert reason =~ "blocked"
  end
end
