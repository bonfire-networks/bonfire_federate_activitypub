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
  # a moderator made up here, beside the real one
  @second_moderator "https://lemmy.local/u/second_moderator"
  @banned "https://lemmy.local/u/banned_person"
  # a community on someone else's host, which lists our community's moderator among its own, and `Block`s published on that host which name our community
  @forger "https://forger.local/c/technology"
  @forged_block_by_moderator "https://forger.local/activities/block/by-moderator"
  @forged_block_by_forger "https://forger.local/activities/block/by-forger"
  @forged_personal_block "https://forger.local/activities/block/personal"

  setup do
    fixtures =
      Map.new(
        ["community", "moderators", "moderator", "admin"],
        fn name -> {name, ThreadiverseFixtures.fixture("lemmy", "lemmy_local_#{name}.json")} end
      )

    forger =
      fixtures["community"]
      |> Jason.encode!()
      |> String.replace("lemmy.local", "forger.local")
      |> Jason.decode!()

    forger_moderators =
      Map.put(fixtures["moderators"], "id", forger["attributedTo"])

    forged_blocks =
      Enum.map(
        [{@forged_block_by_moderator, @moderator}, {@forged_block_by_forger, @forger}],
        fn {id, actor} ->
          %{
            "@context" => "https://www.w3.org/ns/activitystreams",
            "id" => id,
            "type" => "Block",
            "actor" => actor,
            "object" => @banned,
            "target" => @community,
            "audience" => @community,
            "to" => [@public]
          }
        end
      )

    moderators =
      Map.update!(fixtures["moderators"], "orderedItems", &(&1 ++ [@second_moderator]))

    served =
      (Map.values(%{fixtures | "moderators" => moderators}) ++
         [forger, forger_moderators] ++ forged_blocks)
      |> Map.new(&{&1["id"], &1})
      |> Map.put(@banned, ThreadiverseFixtures.author_actor(@banned))
      |> Map.put(@second_moderator, ThreadiverseFixtures.author_actor(@second_moderator))

    # the forger's own block of that person, on behalf of nobody
    served =
      Map.put(
        served,
        @forged_personal_block,
        served[@forged_block_by_forger]
        |> Map.drop(["target", "audience"])
        |> Map.put("id", @forged_personal_block)
      )

    serve(served)

    Process.put(:federating, true)

    group = follow_community_accepted!()

    # the community's moderators are read by the fetch job that making its mirror queued
    Oban.drain_queue(queue: :remote_fetcher, with_recursion: true)

    {:ok, group: group, served: served}
  end

  defp serve(served) do
    mock_global(fn
      %{method: :get, url: url} ->
        case served[url] do
          nil -> %Tesla.Env{status: 404, body: ""}
          doc -> json(doc)
        end

      %{method: :post} ->
        %Tesla.Env{status: 200, body: ""}
    end)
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

  # the person is then an actor we hold, with no `audience` naming the community
  defp know_banned_person! do
    {:ok, _} = AdapterUtils.get_or_fetch_character_by_ap_id(@banned)
    assert {:ok, %{data: %{"type" => "Person"}}} = ActivityPub.Object.get_cached(ap_id: @banned)
  end

  # the community's `Announce` of a ban, in the shape of Lemmy's `block_user.json`
  defp announced_ban_job(sender, relayer \\ @community, banned \\ @banned) do
    n = System.unique_integer([:positive])

    %Oban.Job{
      attempt: 1,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => %{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => "https://lemmy.local/activities/announce/block/#{n}",
          "type" => "Announce",
          "actor" => relayer,
          "to" => [@public],
          "cc" => ["#{@community}/followers"],
          "object" => %{
            "id" => "https://lemmy.local/activities/block/#{n}",
            "type" => "Block",
            "actor" => sender,
            "object" => banned,
            "target" => @community,
            "audience" => @community,
            "to" => [@public],
            "cc" => [@community],
            "summary" => "spam"
          }
        },
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => relayer
      }
    }
  end

  # the community's `Announce` of an unban, in the shape of Lemmy's `undo_block_user.json`: `block` is the undone `Block`, whole or as its id
  defp announced_unban_job(block, relayer \\ @community) do
    n = System.unique_integer([:positive])

    job = announced_ban_job(@moderator, relayer)

    put_in(job.args["params"]["object"], %{
      "id" => "https://lemmy.local/activities/undo/#{n}",
      "type" => "Undo",
      "actor" => @moderator,
      "object" => block,
      "audience" => @community,
      "to" => [@public],
      "cc" => [@community]
    })
  end

  describe "when the community has banned someone" do
    setup %{group: group} do
      job = announced_ban_job(@moderator)
      assert {:ok, _} = ReceiverWorker.perform(job)
      assert banned?(group)

      {:ok, block: job.args["params"]["object"]}
    end

    test "control: a listed moderator's unban, relayed by the community, lifts the ban",
         %{group: group, block: block} do
      assert {:ok, _} = ReceiverWorker.perform(announced_unban_job(block))

      refute banned?(group)
    end

    test "another moderator's unban, relayed by the community, lifts the ban",
         %{group: group, block: block} do
      assert {:ok, _} = ReceiverWorker.perform(unban_by(block, @second_moderator))

      refute banned?(group)
    end

    test "an unban relayed by the community, by someone it does not list as a moderator, is refused by the moderator check",
         %{group: group, block: block} do
      # someone we already hold, so that the refusal is not a failure to find them
      {:ok, _} = AdapterUtils.get_or_fetch_character_by_ap_id(@admin)

      assert {:cancel, {:not_permitted, reason}} =
               ReceiverWorker.perform(unban_by(block, @admin))

      assert reason =~ "moderates the group"

      assert banned?(group)
    end

    test "another moderator's unban leaves a more recent ban of the same person in another community",
         %{group: group, block: block} do
      {:ok, other_group} =
        Bonfire.Federate.ActivityPub.Adapter.maybe_create_remote_actor(%{"id" => @forger})

      Oban.drain_queue(queue: :remote_fetcher, with_recursion: true)

      assert {:ok, _} = ReceiverWorker.perform(other_community_ban_job(@moderator))
      {:ok, banned} = AdapterUtils.get_or_fetch_character_by_ap_id(@banned)
      assert Blocks.is_blocked?(banned, :silence, current_user: other_group)

      assert {:ok, _} = ReceiverWorker.perform(unban_by(block, @second_moderator))

      refute banned?(group)
      assert Blocks.is_blocked?(banned, :silence, current_user: other_group)
    end

    test "an unban naming a moderator, relayed by someone other than the community, is not applied",
         %{group: group, block: block} do
      refute match?({:ok, _}, ReceiverWorker.perform(announced_unban_job(block, @admin)))

      assert banned?(group)
    end

    test "an unban naming the ban by its id, relayed by someone other than the community, is not applied",
         %{group: group, block: block} do
      refute match?({:ok, _}, ReceiverWorker.perform(announced_unban_job(block["id"], @admin)))

      assert banned?(group)
    end

    test "an unban of a ban we do not hold, relayed by someone other than the community, is not applied",
         %{group: group, block: block} do
      unheld = Map.put(block, "id", "https://lemmy.local/activities/block/never-received")

      refute match?({:ok, _}, ReceiverWorker.perform(announced_unban_job(unheld, @admin)))

      assert banned?(group)
    end

    test "an unban carrying the ban we hold but naming the relayer as its community is not applied",
         %{group: group, block: block} do
      altered = Map.put(block, "target", @admin)

      refute match?({:ok, _}, ReceiverWorker.perform(announced_unban_job(altered, @admin)))

      assert banned?(group)
    end

    test "an unban naming by id a ban we do not hold, relayed by someone other than the community, is not applied",
         %{group: group} do
      unheld = "https://lemmy.local/activities/block/never-received"

      refute match?({:ok, _}, ReceiverWorker.perform(announced_unban_job(unheld, @admin)))

      assert banned?(group)
    end
  end

  test "another moderator's unban of one of our users leaves a moderator's own personal block of them",
       %{group: group} do
    user = fake_user!()
    {:ok, actor} = ActivityPub.Actor.get_cached(pointer: user)

    job = announced_ban_job(@moderator, @community, actor.ap_id)
    assert {:ok, _} = ReceiverWorker.perform(job)

    assert {:ok, _} =
             ReceiverWorker.perform(direct_job(personal_block(@moderator, actor.ap_id)))

    {:ok, moderator} = AdapterUtils.get_or_fetch_character_by_ap_id(@moderator)
    assert Blocks.is_blocked?(user, :silence, current_user: group)
    assert Blocks.is_blocked?(user, :ghost, current_user: moderator)

    unban = unban_by(job.args["params"]["object"], @second_moderator)
    assert {:ok, _} = ReceiverWorker.perform(unban)

    refute Blocks.is_blocked?(user, :silence, current_user: group)
    assert Blocks.is_blocked?(user, :ghost, current_user: moderator)
  end

  # a `Block` that came with its own proof or LD signature is kept as received, with only what normalisation changed in `data`, so its `target` is not there
  test "another moderator's unban lifts a ban we keep as the signed document we received",
       %{group: group} do
    job = announced_ban_job(@moderator)
    assert {:ok, _} = ReceiverWorker.perform(job)
    block = job.args["params"]["object"]

    {:ok, held} = ActivityPub.Object.get_uncached(ap_id: block["id"])

    # stored as receipt stores one that carries a proof (which is not verified here)
    signed = Map.put(held.data, "proof", %{"type" => "DataIntegrityProof"})

    assert {:ok, _} =
             ActivityPub.Object.replace(held, signed, :integrity_proof, data_received: signed)

    assert %{data: patch, data_received: %{"target" => @community}} =
             Bonfire.Common.Repo.get(ActivityPub.Object, held.id)

    refute patch["target"], "control: the row's `data` does not have it"

    assert {:ok, _} = ReceiverWorker.perform(unban_by(block, @second_moderator))

    refute banned?(group)
  end

  test "a community's moderator lifts the ban that our moderator of it made",
       %{group: group, served: served} do
    local_moderator = fake_user!()

    {:ok, %{ap_id: local_moderator_ap_id}} =
      ActivityPub.Actor.get_cached(pointer: local_moderator)

    collection = served[@community]["attributedTo"]

    serve(
      Map.update!(served, collection, fn moderators ->
        Map.update!(moderators, "orderedItems", &(&1 ++ [local_moderator_ap_id]))
      end)
    )

    assert {:ok, _} = Bonfire.Classify.Categories.sync_remote_moderators(group, collection)

    {:ok, banned} = AdapterUtils.get_or_fetch_character_by_ap_id(@banned)

    assert {:ok, _} =
             Blocks.block(banned, :silence,
               current_user: local_moderator,
               on_behalf_of: group,
               also_unfollow_and_notify: true
             )

    assert [%{data: block}] =
             Bonfire.Common.Repo.all(ActivityPub.Object)
             |> Enum.filter(&(&1.local and &1.data["type"] == "Block"))

    # the community's echo of it applies it
    echo = announced_job(Map.take(block, ["id"]))
    echo = put_in(echo.args["params"]["object"], block)
    assert {:ok, _} = ReceiverWorker.perform(echo)
    assert banned?(group)

    assert {:ok, _} = ReceiverWorker.perform(unban_by(block, @second_moderator))

    refute banned?(group)
  end

  describe "when the community has banned someone whom its moderator has also blocked personally, and another community forges the unban" do
    setup %{group: group} do
      job = announced_ban_job(@moderator)
      assert {:ok, _} = ReceiverWorker.perform(job)
      assert banned?(group)

      {:ok, moderator} = AdapterUtils.get_or_fetch_character_by_ap_id(@moderator)
      {:ok, banned} = AdapterUtils.get_or_fetch_character_by_ap_id(@banned)
      {:ok, _} = Blocks.block(banned, :ghost, current_user: moderator)
      assert Blocks.is_blocked?(banned, :ghost, current_user: moderator)

      # the forger is a community we know, with its moderators read
      {:ok, _} =
        Bonfire.Federate.ActivityPub.Adapter.maybe_create_remote_actor(%{"id" => @forger})

      Oban.drain_queue(queue: :remote_fetcher, with_recursion: true)

      {:ok, block: job.args["params"]["object"], moderator: moderator, banned: banned}
    end

    test "an unban carrying the ban we hold, naming the forging community as its own, lifts neither",
         %{group: group, block: block, moderator: moderator, banned: banned} do
      altered = Map.put(block, "target", @forger)

      refute match?({:ok, _}, ReceiverWorker.perform(forged_unban_job(altered, @moderator)))

      assert banned?(group)
      assert Blocks.is_blocked?(banned, :ghost, current_user: moderator)
    end

    test "an unban naming by id a ban published on the forger's host in the moderator's name lifts neither",
         %{group: group, moderator: moderator, banned: banned} do
      job = forged_unban_job(@forged_block_by_moderator, @moderator)
      refute match?({:ok, _}, ReceiverWorker.perform(job))

      assert banned?(group)
      assert Blocks.is_blocked?(banned, :ghost, current_user: moderator)
    end

    test "an unban naming by id a ban published on the forger's host in the forger's name lifts neither",
         %{group: group, moderator: moderator, banned: banned} do
      job = forged_unban_job(@forged_block_by_forger, @forger)
      refute match?({:ok, _}, ReceiverWorker.perform(job))

      assert banned?(group)
      assert Blocks.is_blocked?(banned, :ghost, current_user: moderator)
    end

    test "an unban in the moderator's name of a ban the forger published on its own host lifts neither",
         %{group: group, moderator: moderator, banned: banned} do
      job = forged_unban_job(@forged_block_by_forger, @moderator)
      refute match?({:ok, _}, ReceiverWorker.perform(job))

      assert banned?(group)
      assert Blocks.is_blocked?(banned, :ghost, current_user: moderator)
    end

    test "an unban in the moderator's name of the forger's own personal block lifts neither",
         %{group: group, moderator: moderator, banned: banned} do
      job = forged_unban_job(@forged_personal_block, @moderator)
      refute match?({:ok, _}, ReceiverWorker.perform(job))

      assert banned?(group)
      assert Blocks.is_blocked?(banned, :ghost, current_user: moderator)
    end

    # the forger's block of someone who is not ours is refused whatever follows, so this one is of one of our users
    test "an unban in the moderator's name of the forger's own personal block of our user lifts neither",
         %{group: group, moderator: moderator, served: served} do
      user = fake_user!()
      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: user)

      assert {:ok, _} =
               ReceiverWorker.perform(announced_ban_job(@moderator, @community, actor.ap_id))

      {:ok, _} = Blocks.block(user, :ghost, current_user: moderator)
      assert Blocks.is_blocked?(user, :ghost, current_user: moderator)

      serve(Map.update!(served, @forged_personal_block, &Map.put(&1, "object", actor.ap_id)))

      ReceiverWorker.perform(forged_unban_job(@forged_personal_block, @moderator))

      assert Blocks.is_blocked?(user, :silence, current_user: group)
      assert Blocks.is_blocked?(user, :ghost, current_user: moderator)
    end
  end

  describe "when a moderator has personally blocked one of our users" do
    setup do
      user = fake_user!()
      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: user)

      block = personal_block(@moderator, actor.ap_id)
      assert {:ok, _} = ReceiverWorker.perform(direct_job(block))

      {:ok, moderator} = AdapterUtils.get_or_fetch_character_by_ap_id(@moderator)
      assert Blocks.is_blocked?(user, :ghost, current_user: moderator)

      {:ok, user: user, user_ap_id: actor.ap_id, moderator: moderator, block: block}
    end

    test "their own unban carrying the block, sent by them, lifts it",
         %{user: user, moderator: moderator, block: block} do
      assert {:ok, _} = ReceiverWorker.perform(direct_job(undo(block, @moderator)))

      refute Blocks.is_blocked?(user, :ghost, current_user: moderator)
    end

    test "their own unban naming the block by id, sent by them, lifts it",
         %{user: user, moderator: moderator, block: block} do
      assert {:ok, _} = ReceiverWorker.perform(direct_job(undo(block["id"], @moderator)))

      refute Blocks.is_blocked?(user, :ghost, current_user: moderator)
    end

    test "an unban carrying a made-up block in their name, relayed by another community, is not applied",
         %{user: user, moderator: moderator, user_ap_id: user_ap_id} do
      made_up =
        personal_block(@moderator, user_ap_id)
        |> Map.put("id", "https://forger.local/activities/block/made-up")

      refute match?({:ok, _}, ReceiverWorker.perform(forged_unban_job(made_up, @moderator)))

      assert Blocks.is_blocked?(user, :ghost, current_user: moderator)
    end

    test "someone else's unban carrying a block in the moderator's name lifts neither of their blocks",
         %{user: user, moderator: moderator, user_ap_id: user_ap_id} do
      assert {:ok, _} =
               ReceiverWorker.perform(direct_job(personal_block(@admin, user_ap_id)))

      {:ok, admin} = AdapterUtils.get_or_fetch_character_by_ap_id(@admin)
      assert Blocks.is_blocked?(user, :ghost, current_user: admin)

      made_up =
        personal_block(@moderator, user_ap_id)
        |> Map.put("id", "https://lemmy.local/activities/block/made-up")

      refute match?({:ok, _}, ReceiverWorker.perform(direct_job(undo(made_up, @admin))))

      assert Blocks.is_blocked?(user, :ghost, current_user: moderator)
      assert Blocks.is_blocked?(user, :ghost, current_user: admin)
    end

    test "someone else's unban naming the moderator's block by id lifts neither of their blocks",
         %{user: user, moderator: moderator, user_ap_id: user_ap_id, block: block} do
      assert {:ok, _} =
               ReceiverWorker.perform(direct_job(personal_block(@admin, user_ap_id)))

      {:ok, admin} = AdapterUtils.get_or_fetch_character_by_ap_id(@admin)
      assert Blocks.is_blocked?(user, :ghost, current_user: admin)

      refute match?({:ok, _}, ReceiverWorker.perform(direct_job(undo(block["id"], @admin))))

      assert Blocks.is_blocked?(user, :ghost, current_user: moderator)
      assert Blocks.is_blocked?(user, :ghost, current_user: admin)
    end
  end

  test "a like relayed by the community, then its relayed unlike, are applied" do
    note_id = "https://lemmy.local/post/#{System.unique_integer([:positive])}"

    create = %{
      "id" => "#{note_id}/create",
      "type" => "Create",
      "actor" => @admin,
      "to" => [@public],
      "object" => %{
        "id" => note_id,
        "type" => "Note",
        "attributedTo" => @admin,
        "content" => "a post to like",
        "audience" => @community,
        "to" => [@community, @public]
      }
    }

    assert {:ok, _} = ReceiverWorker.perform(announced_job(create))
    assert {:ok, %{pointer_id: post_id}} = ActivityPub.Object.get_cached(ap_id: note_id)
    {:ok, post} = Bonfire.Common.Needles.get(post_id, skip_boundary_check: true)

    like = %{
      "id" => "https://lemmy.local/activities/like/#{System.unique_integer([:positive])}",
      "type" => "Like",
      "actor" => @moderator,
      "object" => note_id,
      "audience" => @community,
      "to" => [@public]
    }

    assert {:ok, _} = ReceiverWorker.perform(announced_job(like))

    {:ok, liker} = AdapterUtils.get_or_fetch_character_by_ap_id(@moderator)
    assert Bonfire.Social.Likes.liked?(liker, post)

    assert {:ok, _} = ReceiverWorker.perform(announced_job(undo(like, @moderator)))

    refute Bonfire.Social.Likes.liked?(liker, post)
  end

  # the community's relayed unban, with the `Undo` made by `sender`
  defp unban_by(block, sender) do
    job = announced_unban_job(block)
    put_in(job.args["params"]["object"]["actor"], sender)
  end

  # the other community's `Announce` of its own ban of the same person
  defp other_community_ban_job(sender) do
    job = announced_ban_job(sender, @forger)
    n = System.unique_integer([:positive])

    params =
      job.args["params"]
      |> Map.put("id", "https://forger.local/activities/announce/block/#{n}")
      |> Map.put("cc", ["#{@forger}/followers"])
      |> update_in(["object"], fn block ->
        Map.merge(block, %{
          "id" => "https://forger.local/activities/block/#{n}",
          "target" => @forger,
          "audience" => @forger,
          "cc" => [@forger]
        })
      end)

    put_in(job.args["params"], params)
  end

  # a person's `Block` of one of our users, on behalf of nobody
  defp personal_block(sender, user_ap_id) do
    %{
      "id" => "#{sender}/blocks/#{System.unique_integer([:positive])}",
      "type" => "Block",
      "actor" => sender,
      "object" => user_ap_id,
      "to" => [user_ap_id]
    }
  end

  defp undo(undone, sender) do
    %{
      "id" => "#{sender}/undos/#{System.unique_integer([:positive])}",
      "type" => "Undo",
      "actor" => sender,
      "object" => undone,
      "to" => [@public]
    }
  end

  # as delivered by its own actor, not relayed
  defp direct_job(activity) do
    %Oban.Job{
      attempt: 1,
      args: %{
        "op" => "incoming_ap_doc",
        "params" => Map.put(activity, "@context", "https://www.w3.org/ns/activitystreams"),
        "repo" => ActivityPub.Utils.repo(),
        "signed_by" => activity["actor"]
      }
    }
  end

  # the community's `Announce` of any activity
  defp announced_job(activity) do
    job = announced_ban_job(@moderator)

    put_in(job.args["params"]["object"], Map.put(activity, "audience", @community))
  end

  # an unban from the forging community: its own `Announce` of an `Undo` on its own host
  defp forged_unban_job(block, sender) do
    job = announced_unban_job(block, @forger)
    n = System.unique_integer([:positive])

    params =
      job.args["params"]
      |> Map.put("id", "https://forger.local/activities/announce/#{n}")
      |> put_in(["object", "id"], "https://forger.local/activities/undo/#{n}")
      |> put_in(["object", "actor"], sender)

    put_in(job.args["params"], params)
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

  describe "when we already know the banned person" do
    setup do
      know_banned_person!()
      :ok
    end

    test "a ban by a listed moderator, relayed by the community, applies", %{group: group} do
      assert {:ok, _} = ReceiverWorker.perform(announced_ban_job(@moderator))

      assert banned?(group)
    end

    test "a ban by someone the community does not list as a moderator is cancelled with a reason",
         %{group: group} do
      assert {:cancel, {:not_permitted, reason}} =
               ReceiverWorker.perform(announced_ban_job(@admin))

      assert reason =~ "moderates the group"

      refute banned?(group)
    end

    test "a ban naming a moderator, relayed by someone other than the community, is not applied",
         %{group: group} do
      refute match?({:ok, _}, ReceiverWorker.perform(announced_ban_job(@moderator, @admin)))

      refute banned?(group)
    end
  end

  test "a ban naming a moderator, relayed by someone other than the community, is not applied to a person we do not know yet",
       %{group: group} do
    refute match?({:ok, _}, ReceiverWorker.perform(announced_ban_job(@moderator, @admin)))

    refute banned?(group)
  end

  describe "when the banned person is one of our users" do
    setup do
      user = fake_user!()
      {:ok, actor} = ActivityPub.Actor.get_cached(pointer: user)

      {:ok, user: user, user_ap_id: actor.ap_id}
    end

    test "a ban by a listed moderator, relayed by the community, applies",
         %{group: group, user: user, user_ap_id: user_ap_id} do
      assert {:ok, _} =
               ReceiverWorker.perform(announced_ban_job(@moderator, @community, user_ap_id))

      assert Blocks.is_blocked?(user, :silence, current_user: group)
    end

    test "a ban naming a moderator, relayed by someone other than the community, is not applied",
         %{group: group, user: user, user_ap_id: user_ap_id} do
      refute match?(
               {:ok, _},
               ReceiverWorker.perform(announced_ban_job(@moderator, @admin, user_ap_id))
             )

      refute Blocks.is_blocked?(user, :silence, current_user: group)
    end
  end
end
