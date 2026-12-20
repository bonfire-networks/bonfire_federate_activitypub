defmodule Bonfire.Federate.ActivityPub.LocalActorKeysTest do
  @moduledoc """
  Updating one of our actors (eg. a local `Update` of it) keeps its signing key: an actor has one key for its whole life, as some servers (eg. GoToSocial) keep the first key they fetch for an actor and accept no other.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: true

  import Ecto.Query

  @moduletag :federation

  alias Bonfire.Federate.ActivityPub.AdapterUtils

  test "updating a local user's actor keeps its signing key" do
    user = fake_user!()
    {:ok, actor} = ActivityPub.Actor.get_cached(pointer: user)
    {:ok, actor} = ActivityPub.Safety.Keys.ensure_keys_present(actor)
    key = stored_key(id(user))
    assert is_binary(key)

    assert {:ok, _} =
             ActivityPub.Actor.update_actor(
               actor.ap_id,
               %{actor.data | "summary" => "updated"},
               nil,
               true
             )

    assert stored_key(id(user)) == key
  end

  test "updating the service actor keeps its signing key" do
    {:ok, actor} = ActivityPub.Utils.service_actor()
    service_id = AdapterUtils.service_character_id()
    key = stored_key(service_id)
    assert is_binary(key)

    assert {:ok, _} = ActivityPub.Actor.update_actor(actor.ap_id, actor.data, nil, true)

    assert stored_key(service_id) == key
  end

  defp stored_key(id) do
    repo().one(
      from(a in Bonfire.Data.ActivityPub.Actor, where: a.id == ^id, select: a.signing_key)
    )
  end
end
