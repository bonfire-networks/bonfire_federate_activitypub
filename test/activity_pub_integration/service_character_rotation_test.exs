defmodule Bonfire.Federate.ActivityPub.ServiceCharacterRotationTest do
  @moduledoc """
  The instance bot signs our fetches. Its id and handle come from config, so an admin can replace it with a bot no other server has seen, eg. when servers that keep the first key they fetched (GoToSocial) hold an old key of it. Earlier bots stay accounts of ours, listed in `reserved_username_actor_ids`.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: true

  @moduletag :federation

  alias Bonfire.Federate.ActivityPub.AdapterUtils

  @default_id "1NSTANCEB0TACT0RSACTS4M0DS"
  @legacy_id "1ACT1V1TYPVBREM0TESFETCHER"

  test "fetches are signed as the instance bot" do
    {:ok, actor} = ActivityPub.Utils.service_actor()

    assert id(actor.pointer) == @default_id
    assert actor.data["preferredUsername"] == "Instance_Bot"
    assert actor.data["name"] == "#{Bonfire.Common.URIs.base_uri().host} bot"
    assert String.ends_with?(actor.ap_id, "/pub/actors/Instance_Bot")

    assert key_id(actor) == actor.ap_id <> "#main-key"
  end

  test "an admin can rotate to another id and handle" do
    {:ok, default_bot} = ActivityPub.Utils.service_actor()
    rotated_id = Needle.UID.generate()
    Process.put([:bonfire_federate_activitypub, :service_character_id], rotated_id)
    Process.put([:bonfire_federate_activitypub, :service_character_username], "Rotated Bot")

    {:ok, actor} = ActivityPub.Utils.service_actor()

    assert id(actor.pointer) == rotated_id
    assert actor.data["preferredUsername"] == "Rotated_Bot"
    assert is_binary(actor.keys) and actor.keys != default_bot.keys
    assert key_id(actor) == actor.ap_id <> "#main-key"
  end

  test "an invalid configured id falls back to the default bot" do
    Process.put([:bonfire_federate_activitypub, :service_character_id], "not a uid")

    {:ok, actor} = ActivityPub.Utils.service_actor()

    assert id(actor.pointer) == @default_id
  end

  test "the old and the new bot both stay out of the user list" do
    person = fake_user!()
    legacy_bot = AdapterUtils.get_or_create_service_character(@legacy_id, "Federation Bot")
    {:ok, bot} = ActivityPub.Utils.service_actor()

    listed = Bonfire.Me.Users.Queries.list(:local) |> repo().all() |> Enum.map(&id/1)

    # the list itself works: a person is in it
    assert id(person) in listed
    refute id(legacy_bot) in listed
    refute id(bot.pointer) in listed
  end

  test "a taken handle falls back to a free one" do
    # a bot that isn't made yet, with a handle a person already has (as `Instance_Bot` may be on an instance)
    fake_user!(fake_account!(), %{username: "Taken_Handle", name: "Someone"})
    rotated_id = Needle.UID.generate()
    Process.put([:bonfire_federate_activitypub, :service_character_id], rotated_id)
    Process.put([:bonfire_federate_activitypub, :service_character_username], "Taken Handle")

    {:ok, actor} = ActivityPub.Utils.service_actor()

    assert id(actor.pointer) == rotated_id
    assert actor.data["preferredUsername"] == "Taken_Handle_2"
  end

  # the `keyId` of a draft-cavage fetch signature, which is what a server looks the key up by
  defp key_id(_actor) do
    [{"signature", signature} | _] =
      ActivityPub.Safety.Keys.maybe_add_fetch_signature_headers([], "https://example.com/users/x",
        signature_format: :cavage
      )

    [_, key_id] = Regex.run(~r/keyId="([^"]+)"/, signature)
    key_id
  end
end
