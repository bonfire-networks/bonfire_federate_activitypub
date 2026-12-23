defmodule Bonfire.Federate.ActivityPub.DeliveredActivityFetchSignerTest do
  @moduledoc """
  What a delivered activity points to by URL is fetched signed as the local user the activity is addressed to, so the origin serves what it shows that user (a post only they may read). Tried in order: the owner of the inbox it was delivered to, a local user among its addressees (`to`, `cc`, `bto`, `bcc`, `audience`), then, when it is for its sender's followers and not the public, one of our users who follows the sender. Else the service actor signs.

  Limitation: the origin, which may be a third server, learns which of our users the fetch is for.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :federation

  import Tesla.Mock

  alias ActivityPub.Federator.Worker.ReceiverHelpers

  @sender "https://mocked.local/users/karen"
  @object_url "https://mocked.local/objects/for-recipient"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    test = self()

    mock(fn
      %{method: :get, url: @object_url, headers: headers} ->
        send(test, {:signed_with, signing_headers(headers)})

        json(%{
          "@context" => "https://www.w3.org/ns/activitystreams",
          "id" => @object_url,
          "type" => "Note",
          "content" => "for a recipient",
          "attributedTo" => @sender,
          "to" => [@public]
        })

      %{method: :get, url: @sender} ->
        json(Simulate.actor_json(@sender))

      %{method: :get, url: "https://mocked.local/.well-known/" <> _} ->
        %Tesla.Env{status: 404, body: ""}

      # the delivery of a local user's Follow
      %{method: :post} ->
        %Tesla.Env{status: 200, body: "ok"}
    end)

    # known before anything it sends is handled, as a delivery's signature check fetches its actor
    assert {:ok, _} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @sender)

    user = fake_user!()
    {:ok, recipient} = ActivityPub.Actor.get_cached(pointer: user.id)
    {:ok, service} = ActivityPub.Utils.service_actor()

    %{recipient: recipient, service: service}
  end

  defp signing_headers(headers) do
    for {k, v} <- headers, String.downcase(k) in ["signature", "signature-input"], do: v
  end

  # delivered to our inbox over the sender's verified HTTP signature, as the receiver worker gets it
  # `inbox` is what the controller adds for a delivery to one actor's inbox: `"inbox_owner"`, the owner's id or `"@username"`, as the route names them
  defp deliver(activity, inbox \\ %{}) do
    ReceiverHelpers.perform(
      %Oban.Job{
        args:
          Map.merge(
            %{
              "op" => "incoming_ap_doc",
              "params" => activity,
              "signed_by" => @sender,
              "repo" => ActivityPub.Utils.repo()
            },
            inbox
          )
      },
      :verified
    )
  end

  defp boost(addressing) do
    Map.merge(
      %{
        "id" => "#{@sender}/announces/#{System.unique_integer([:positive])}",
        "type" => "Announce",
        "actor" => @sender,
        "object" => @object_url
      },
      addressing
    )
  end

  defp reply(addressing) do
    note_id = "https://mocked.local/objects/reply-#{System.unique_integer([:positive])}"

    note =
      Map.merge(
        %{
          "id" => note_id,
          "type" => "Note",
          "content" => "a reply",
          "attributedTo" => @sender,
          "inReplyTo" => @object_url
        },
        addressing
      )

    Map.merge(
      %{"id" => note_id <> "/activity", "type" => "Create", "actor" => @sender, "object" => note},
      addressing
    )
  end

  defp signed_by?(actor) do
    assert_received {:signed_with, values}
    assert values != [], "control: the fetch is signed"
    Enum.any?(values, &String.contains?(&1, actor.ap_id))
  end

  test "the object of a boost addressed to a local user is fetched signed as that user", %{
    recipient: recipient
  } do
    assert {:ok, _} = deliver(boost(%{"to" => [recipient.ap_id]}))
    assert signed_by?(recipient)
  end

  test "a local user in `cc` signs too, after any in `to`", %{recipient: recipient} do
    assert {:ok, _} = deliver(boost(%{"to" => [@public], "cc" => [recipient.ap_id]}))
    assert signed_by?(recipient)
  end

  for field <- ["bto", "bcc", "audience"] do
    test "a local user in `#{field}` signs too", %{recipient: recipient} do
      assert {:ok, _} =
               deliver(boost(%{"to" => [@public], unquote(field) => [recipient.ap_id]}))

      assert signed_by?(recipient)
    end
  end

  test "the post a delivered reply answers is fetched signed as the local user it is addressed to",
       %{recipient: recipient} do
    # as in the receiver worker, where the post replied to is fetched at once and not by a job of its own
    Process.put(:ap_oban_worker, true)

    assert {:ok, _} = deliver(reply(%{"to" => [recipient.ap_id]}))
    assert signed_by?(recipient)
  end

  test "the post a delivered post quotes is fetched signed as the local user it is addressed to",
       %{recipient: recipient} do
    note_id = "https://mocked.local/objects/quoting-#{System.unique_integer([:positive])}"
    addressing = %{"to" => [recipient.ap_id]}

    note =
      Map.merge(addressing, %{
        "id" => note_id,
        "type" => "Note",
        "content" => "quoting a post",
        "attributedTo" => @sender,
        "quoteUrl" => @object_url
      })

    assert {:ok, _} =
             deliver(
               Map.merge(addressing, %{
                 "id" => note_id <> "/activity",
                 "type" => "Create",
                 "actor" => @sender,
                 "object" => note
               })
             )

    assert signed_by?(recipient)
  end

  describe "delivered to one actor's inbox" do
    test "the owner of the inbox signs, named by id", %{recipient: recipient} do
      assert {:ok, _} =
               deliver(boost(%{"to" => [@public]}), %{"inbox_owner" => recipient.pointer_id})

      assert signed_by?(recipient)
    end

    test "the owner of the inbox signs, named by username", %{recipient: recipient} do
      assert {:ok, _} =
               deliver(boost(%{"to" => [@public]}), %{"inbox_owner" => "@" <> recipient.username})

      assert signed_by?(recipient)
    end

    test "the owner of the inbox signs before a local user the activity names", %{
      recipient: owner
    } do
      {:ok, named} = ActivityPub.Actor.get_cached(pointer: fake_user!().id)

      assert {:ok, _} =
               deliver(boost(%{"to" => [named.ap_id]}), %{"inbox_owner" => owner.pointer_id})

      assert_received {:signed_with, values}
      assert Enum.any?(values, &String.contains?(&1, owner.ap_id))
      refute Enum.any?(values, &String.contains?(&1, named.ap_id))
    end
  end

  # the adapter fetches what a post quotes: it is told whose inbox the post came to
  test "the post a post delivered to one actor's inbox quotes is fetched signed as the owner", %{
    recipient: owner
  } do
    note_id = "https://mocked.local/objects/quoting-#{System.unique_integer([:positive])}"

    note = %{
      "id" => note_id,
      "type" => "Note",
      "content" => "quoting a post",
      "attributedTo" => @sender,
      "to" => [@public],
      "quoteUrl" => @object_url
    }

    assert {:ok, _} =
             deliver(
               %{
                 "id" => note_id <> "/activity",
                 "type" => "Create",
                 "actor" => @sender,
                 "to" => [@public],
                 "object" => note
               },
               %{"inbox_owner" => owner.pointer_id}
             )

    assert signed_by?(owner)
  end

  # a post for its author's followers names no user of ours: one of our users who follows the author signs, as the origin serves it to them
  describe "addressed to the sender's followers" do
    setup %{recipient: recipient} do
      {:ok, follower} = Bonfire.Me.Users.by_username(recipient.username)
      {:ok, followed} = Bonfire.Me.Users.by_ap_id(@sender)

      {:ok, follow} = Bonfire.Social.Graph.Follows.follow(follower, followed)
      {:ok, follow_activity} = Bonfire.Federate.ActivityPub.Outgoing.push_now!(follow)

      assert {:ok, _} =
               ActivityPub.Federator.Transformer.handle_incoming(
                 %{
                   "id" => "#{@sender}/accepts/#{System.unique_integer([:positive])}",
                   "type" => "Accept",
                   "actor" => @sender,
                   "to" => [recipient.ap_id],
                   "object" => follow_activity.data
                 },
                 from_inbox: true
               )

      assert Bonfire.Social.Graph.Follows.following?(follower, followed),
             "control: our user follows the sender"

      :ok
    end

    test "and not to the public: a local follower of the sender signs", %{recipient: follower} do
      assert {:ok, _} = deliver(boost(%{"to" => ["#{@sender}/followers"]}))
      assert signed_by?(follower)
    end

    test "control: and to the public too, the service actor signs", %{
      recipient: follower,
      service: service
    } do
      assert {:ok, _} = deliver(boost(%{"to" => [@public], "cc" => ["#{@sender}/followers"]}))

      assert_received {:signed_with, values}
      assert Enum.any?(values, &String.contains?(&1, service.ap_id))
      refute Enum.any?(values, &String.contains?(&1, follower.ap_id))
    end

    test "control: not to the public, and not to the sender's followers, the service actor signs",
         %{recipient: follower, service: service} do
      assert {:ok, _} = deliver(boost(%{"to" => ["https://mocked.local/users/someone-else"]}))

      assert_received {:signed_with, values}
      assert Enum.any?(values, &String.contains?(&1, service.ap_id))
      refute Enum.any?(values, &String.contains?(&1, follower.ap_id))
    end
  end

  test "control: a boost that names no local user is fetched signed as the service actor", %{
    recipient: recipient,
    service: service
  } do
    assert {:ok, _} = deliver(boost(%{"to" => [@public], "cc" => ["#{@sender}/followers"]}))

    assert_received {:signed_with, values}
    assert Enum.any?(values, &String.contains?(&1, service.ap_id))
    refute Enum.any?(values, &String.contains?(&1, recipient.ap_id))
  end

  # a collection of ours is not a user: nobody is looked up for it, and the service actor signs
  test "control: a boost addressed to a local user's followers is fetched signed as the service actor",
       %{recipient: recipient, service: service} do
    followers = recipient.data["followers"]
    assert is_binary(followers), "control: the local user has a followers collection"

    assert {:ok, _} = deliver(boost(%{"to" => [@public], "cc" => [followers]}))

    assert_received {:signed_with, values}
    assert Enum.any?(values, &String.contains?(&1, service.ap_id))
  end
end
