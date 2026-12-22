defmodule Bonfire.Federate.ActivityPub.Boundaries.SkipDeliveryMRFTest do
  @moduledoc "A local activity addressed to nobody is dropped, unless our own code stores it without delivering it (`skip_delivery`), to hold the object of what is sent inside another activity."
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :federation

  alias Bonfire.Federate.ActivityPub.BoundariesMRF

  setup do
    {:ok, %{ap_id: author}} = ActivityPub.Actor.get_cached(pointer: fake_user!())

    {:ok, activity: unaddressed(author)}
  end

  defp unaddressed(actor),
    do: %{
      "type" => "Create",
      "actor" => actor,
      "object" => %{"type" => "Event", "actor" => actor}
    }

  test "keeps a local one sent with `skip_delivery: true`", %{activity: activity} do
    assert {:ok, _} = BoundariesMRF.filter(activity, is_local: true, skip_delivery: true)
  end

  test "control: drops a local one without `skip_delivery`", %{activity: activity} do
    assert :ignore = BoundariesMRF.filter(activity, is_local: true)
  end

  test "control: rejects a remote one, whatever `skip_delivery` says" do
    activity = unaddressed("https://remote.local/users/sam")

    assert {:reject, _} = BoundariesMRF.filter(activity, is_local: false, skip_delivery: true)
  end
end
