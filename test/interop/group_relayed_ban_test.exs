defmodule Bonfire.Federate.ActivityPub.GroupRelayedBanTest do
  @moduledoc """
  A community we mirror relays (`Announce`) a ban (`Block` with the community as `target`). One from someone it lists as a moderator applies. One from someone it does not list (here an admin of the community's instance) is a refusal a retry won't change, so its job ends as cancelled with a reason. The community, its moderators collection and both senders are real Lemmy documents, with their hosts renamed.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  @moduletag :backend

  import Tesla.Mock

  alias ActivityPub.Federator.Workers.ReceiverWorker
  alias Bonfire.Boundaries.Blocks
  alias Bonfire.Federate.ActivityPub.AdapterUtils
  alias Bonfire.Federate.ActivityPub.Test.ThreadiverseFixtures

  @public "https://www.w3.org/ns/activitystreams#Public"
  @community "https://lemmy.local/c/technology"
  @moderator "https://lemmy.local/u/BrikoX"
  @admin "https://lemmy.local/u/Demigodrick"
  @banned "https://lemmy.local/u/banned_person"

  setup do
    served =
      Map.new(
        ["community", "moderators", "moderator", "admin"],
        fn name ->
          doc = ThreadiverseFixtures.fixture("lemmy", "lemmy_local_#{name}.json")
          {doc["id"], doc}
        end
      )
      |> Map.put(@banned, ThreadiverseFixtures.author_actor(@banned))

    mock_global(fn
      %{method: :get, url: url} ->
        case served[url] do
          nil -> %Tesla.Env{status: 404, body: ""}
          doc -> json(doc)
        end

      %{method: :post} ->
        %Tesla.Env{status: 200, body: ""}
    end)

    Process.put(:federating, true)

    group = follow_community_accepted!()

    # the community's moderators are read by the fetch job that making its mirror queued
    Oban.drain_queue(queue: :remote_fetcher, with_recursion: true)

    {:ok, group: group}
  end

  # read only after the ban was delivered, as on a first ban of someone we do not know yet
  defp banned?(group) do
    {:ok, banned} = AdapterUtils.get_or_fetch_character_by_ap_id(@banned)
    Blocks.is_blocked?(banned, :silence, current_user: group)
  end

  defp follow_community_accepted! do
    follower = fake_user!()
    {:ok, follower_actor} = ActivityPub.Actor.get_cached(pointer: follower)

    {:ok, group} =
      Bonfire.Federate.ActivityPub.Adapter.maybe_create_remote_actor(%{"id" => @community})

    {:ok, request} = Bonfire.Social.Graph.Follows.follow(follower, group)
    follow_activity = Bonfire.Federate.ActivityPub.Outgoing.ap_activity!(request)

    {:ok, _} =
      ActivityPub.Federator.Transformer.handle_incoming(%{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => "#{@community}/accept/#{System.unique_integer([:positive])}",
        "type" => "Accept",
        "actor" => @community,
        "to" => [follower_actor.ap_id],
        "object" => %{
          "id" => follow_activity.data["id"],
          "type" => "Follow",
          "actor" => follower_actor.ap_id,
          "object" => @community,
          "state" => "pending"
        }
      })

    group
  end

  # the community's `Announce` of a ban, in the shape of Lemmy's `block_user.json`
  defp announced_ban_job(sender) do
    n = System.unique_integer([:positive])

    %Oban.Job{
      attempt: 1,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => %{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => "https://lemmy.local/activities/announce/block/#{n}",
          "type" => "Announce",
          "actor" => @community,
          "to" => [@public],
          "cc" => ["#{@community}/followers"],
          "object" => %{
            "id" => "https://lemmy.local/activities/block/#{n}",
            "type" => "Block",
            "actor" => sender,
            "object" => @banned,
            "target" => @community,
            "audience" => @community,
            "to" => [@public],
            "cc" => [@community],
            "summary" => "spam"
          }
        },
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => @community
      }
    }
  end

  test "control: a ban by a listed moderator, relayed by the community, applies", %{group: group} do
    assert {:ok, _} = ReceiverWorker.perform(announced_ban_job(@moderator))

    assert banned?(group)
  end

  test "a ban by someone the community does not list as a moderator is cancelled with a reason",
       %{
         group: group
       } do
    assert {:cancel, {:not_permitted, reason}} = ReceiverWorker.perform(announced_ban_job(@admin))
    assert reason =~ "moderates the group"

    refute banned?(group)
  end
end
