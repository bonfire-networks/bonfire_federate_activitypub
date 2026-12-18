defmodule Bonfire.Federate.ActivityPub.GroupRelayBoundariesTest do
  @moduledoc """
  The boundary of a post that a community we mirror relays to us (FEP-1b12, an `Announce` of its `Create`), by whether the post is IN the community or only relayed by it:

  - it names the community (in `audience`, `to` or `cc`): it is published in our mirror of it, with the community's boundary, and its author's `interactionPolicy` can still narrow that (eg. only they may reply);
  - it doesn't: it isn't published in our mirror, which only boosts it, so it keeps its own boundary and its whole policy, as if it had arrived directly, and doesn't carry the community's ACLs.

  A post in the community carries the community's own ACLs (its moderators', and its block ACLs for whoever it banned), so it can be moderated there.

  Built from the Lemmy capture `fixtures/lemmy/announce_create_page_text.json`, with the post's addressing and policy changed per test.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false
  @moduletag :federation

  import Tesla.Mock
  import Bonfire.Federate.ActivityPub.Test.ThreadiverseFixtures

  alias Bonfire.Federate.ActivityPub.Simulate

  @community "https://lemmy.local/c/technology"
  @author "https://lemmy.local/u/leanleft"
  @author_followers "#{@author}/followers"
  @public "https://www.w3.org/ns/activitystreams#Public"
  @lemmy %{
    name: "Lemmy",
    dir: "lemmy",
    id: @community,
    actor: "community_actor.json",
    announces: ["announce_create_page_text.json"]
  }

  setup do
    # each test relays a post of its own, served at its own id, since a relayed `Create` is checked against what its origin serves
    Process.put(:served_posts, %{})

    served =
      Map.new(
        served_for([@lemmy]) ++
          [{@author, author_actor(@author) |> Map.put("followers", @author_followers)}]
      )

    mock(fn
      %{method: :get, url: url} ->
        case Process.get(:served_posts, %{})[url] || served[url] do
          nil -> %Tesla.Env{status: 404, body: ""}
          body -> json(body)
        end

      %{method: :post} ->
        %Tesla.Env{status: 202, body: ""}
    end)

    assert {:ok, group} =
             Bonfire.Federate.ActivityPub.Adapter.maybe_create_remote_actor(@community)

    %{group: group}
  end

  # the community's relay of a post by `@author`, with the post's `to`/`cc`/`audience` replaced by `addressing` and `object` merged into it
  defp relay(addressing, object \\ %{}) do
    unique = System.unique_integer([:positive])
    announce = fixture("lemmy", "announce_create_page_text.json")

    post =
      announce["object"]["object"]
      |> Map.drop(["audience"])
      |> Map.merge(%{"id" => "https://lemmy.local/post/relayed#{unique}"})
      |> Map.merge(addressing)
      |> Map.merge(object)

    create =
      announce["object"]
      |> Map.drop(["audience"])
      |> Map.merge(%{"id" => "https://lemmy.local/activities/create/relayed#{unique}"})
      |> Map.merge(Map.take(addressing, ["to", "cc", "audience"]))
      |> Map.put("object", post)

    Process.put(:served_posts, Map.put(Process.get(:served_posts, %{}), post["id"], post))

    announce
    |> Map.put("id", "#{@community}/activities/announce/relayed#{unique}")
    |> Map.put("object", create)
    |> receive_announce()

    announced_post!("relayed post", post["id"])
  end

  defp in_community, do: %{"to" => [@community, @public], "cc" => [], "audience" => @community}

  defp carries_community_acls?(post, group) do
    acl_ids = Bonfire.Classify.Boundaries.acl_ids_for_published_in(group)
    acl_ids != [] and Enum.all?(acl_ids, &Bonfire.Boundaries.Controlleds.has_any_acl?(post, [&1]))
  end

  describe "a post in the community" do
    test "is readable, with the community's ACLs", %{group: group} do
      post = relay(in_community())

      # the positive first
      assert Bonfire.Boundaries.can?(fake_user!(), [:see, :read], post)
      assert carries_community_acls?(post, group)
    end

    test "that only its author may reply to can't be replied to by others here" do
      outsider = fake_user!()

      # control: without a policy, anyone may reply
      assert Bonfire.Boundaries.can?(outsider, :reply, relay(in_community()))

      post =
        relay(in_community(), %{
          "interactionPolicy" => %{"canReply" => %{"automaticApproval" => [@author]}}
        })

      assert Bonfire.Boundaries.can?(outsider, :read, post)
      refute Bonfire.Boundaries.can?(outsider, :reply, post), "the author's policy was lost"
    end
  end

  describe "a post only relayed by the community, which doesn't name it" do
    test "keeps its own boundary: addressed to its author's followers, others here can't read it",
         %{group: group} do
      non_follower = fake_user!()

      # control: the same, addressed publicly, is readable
      assert Bonfire.Boundaries.can?(
               non_follower,
               [:see, :read],
               relay(%{"to" => [@public], "cc" => []})
             )

      post = relay(%{"to" => [@author_followers], "cc" => []})

      refute Bonfire.Boundaries.can?(non_follower, [:see, :read], post),
             "the community's boundary replaced the post's own"

      # it isn't published in the community, which only boosts it, so the community's ACLs aren't on it either
      refute carries_community_acls?(post, group)
    end
  end
end
