defmodule Bonfire.Federate.ActivityPub.GroupJoinRefusedCancelledTest do
  @moduledoc """
  An incoming `Join` that names no group we host is a refusal a retry won't change, so its job ends as cancelled, not as an error that is retried and reported.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  @moduletag :backend

  import Tesla.Mock

  alias Bonfire.Classify.Categories
  alias Bonfire.Classify.Simulate
  alias Bonfire.Federate.ActivityPub.Simulate, as: APSimulate
  alias ActivityPub.Federator.Workers.ReceiverFollowsWorker

  @remote_actor "https://lemmy.local/u/joiner"
  @elsewhere "https://elsewhere.local/groups/cooks"

  setup do
    mock(fn
      %{method: :get, url: @remote_actor} ->
        json(APSimulate.actor_json(@remote_actor, "joiner"))

      %{method: :get, url: @elsewhere} ->
        json(APSimulate.actor_json(@elsewhere, "cooks", %{"type" => "Group"}))

      %{method: :post} ->
        %Tesla.Env{status: 202, body: ""}

      %{method: :get} ->
        %Tesla.Env{status: 404, body: ""}
    end)

    creator = fake_user!()
    group = Simulate.fake_group!(creator)

    assert :ok =
             Bonfire.Classify.Boundaries.replace(group, creator, %{
               membership: "open",
               visibility: "global",
               participation: "anyone",
               default_content_visibility: "public"
             })

    {:ok, actor} = ActivityPub.Actor.get_cached(pointer: group)

    %{group: group, group_ap_id: actor.ap_id}
  end

  defp job(object) do
    activity = %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "type" => "Join",
      "id" => "#{@remote_actor}/join/#{System.unique_integer([:positive])}",
      "actor" => @remote_actor,
      "object" => object,
      "to" => [object]
    }

    %Oban.Job{
      attempt: 1,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => activity,
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => @remote_actor
      }
    }
  end

  test "control: a Join of a group we host is applied", %{group: group, group_ap_id: group_ap_id} do
    assert {:ok, _} = ReceiverFollowsWorker.perform(job(group_ap_id))

    {:ok, user} =
      Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_and_create_by_uri(@remote_actor)

    assert Categories.member?(user, group)
  end

  test "a Join of a group hosted elsewhere is cancelled" do
    assert {:cancel, _} = ReceiverFollowsWorker.perform(job(@elsewhere))
  end
end
