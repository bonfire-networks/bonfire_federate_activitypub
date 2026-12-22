defmodule Bonfire.Federate.ActivityPub.Boundaries.AttributedToListBlocksTest do
  @moduledoc "Blocks apply to every actor an object's `attributedTo` list names."
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :federation

  alias ActivityPub.Config
  alias Bonfire.Federate.ActivityPub.AdapterUtils
  alias Bonfire.Federate.ActivityPub.BoundariesMRF

  @allowed "https://allowed.local/users/ann"
  @blocked "https://blocked.local/users/bob"

  setup do
    original = Config.get!(:boundaries)
    Config.put(:boundaries, block: ["blocked.local"], ghost_them: [], silence_them: [])
    on_exit(fn -> Config.put(:boundaries, original) end)
  end

  test "rejects a remote `Create` whose object also names a blocked actor" do
    {:ok, %{ap_id: local}} = ActivityPub.Actor.get_cached(pointer: fake_user!())

    activity = %{
      "type" => "Create",
      "actor" => @allowed,
      "to" => ["https://www.w3.org/ns/activitystreams#Public", local],
      "object" => %{
        "type" => "Note",
        "actor" => @allowed,
        "attributedTo" => [@allowed, @blocked]
      }
    }

    assert reject_or_no_recipients?(BoundariesMRF.filter(activity, false))
  end

  test "a like of an object with a list concerns each actor in it" do
    assert [@allowed, @blocked] ==
             AdapterUtils.object_implied_actor_ids(%{
               "type" => "Like",
               "object" => %{"attributedTo" => [@allowed, @blocked]}
             })
  end
end
