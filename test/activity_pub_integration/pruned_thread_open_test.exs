defmodule Bonfire.Federate.ActivityPub.PrunedThreadOpenTest do
  @moduledoc """
  A local user opens a thread of a remote post whose `ap_object` rows were pruned (`ActivityPub.Pruner`) while Bonfire still holds the post and its `Peered` canonical URI. Opening it asks to sync the thread (the "fetch_thread" event of `Bonfire.Social.Feeds.LiveHandler`, which asks the fetcher with the post's pointer, and when that fails, with the AP id Bonfire holds in `Peered`): the post is to be fetched again from its origin, and shown.
  """
  use Bonfire.Federate.ActivityPub.ConnCase, async: false

  @moduletag :federation

  import Tesla.Mock
  import Bonfire.Federate.ActivityPub.DataHelpers, only: [prune_ap_rows!: 1]

  alias ActivityPub.Federator.Transformer
  alias Bonfire.Federate.ActivityPub.Simulate, as: APSimulate

  @author "https://mocked.local/users/karen"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    n = System.unique_integer([:positive])
    root_id = "#{@author}/statuses/root-#{n}"
    reply_id = "#{@author}/statuses/reply-#{n}"
    root_text = "the root of a thread #{n}"
    reply_text = "a reply in the thread #{n}"

    root = note(root_id, root_text, %{"replies" => [reply_id]})
    reply = note(reply_id, reply_text, %{"inReplyTo" => root_id})

    mock_global(fn
      %{method: :get, url: @author} -> json(APSimulate.actor_json(@author, "karen"))
      %{method: :get, url: ^root_id} -> json(ld(root))
      %{method: :get, url: ^reply_id} -> json(ld(reply))
      %{method: :post} -> %Tesla.Env{status: 202, body: ""}
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)

    root_pointer = receive_post!(root)
    reply_pointer = receive_post!(reply)

    account = fake_account!()
    me = fake_user!(account)

    %{
      root: root,
      reply: reply,
      root_pointer: root_pointer,
      reply_pointer: reply_pointer,
      conn: conn(user: me, account: account)
    }
  end

  defp note(id, text, extra) do
    Map.merge(
      %{
        "id" => id,
        "type" => "Note",
        "attributedTo" => @author,
        "content" => "<p>#{text}</p>",
        "to" => [@public]
      },
      extra
    )
  end

  defp ld(doc), do: Map.put(doc, "@context", "https://www.w3.org/ns/activitystreams")

  defp receive_post!(note) do
    assert {:ok, %{pointer: %{id: pointer_id}}} =
             Transformer.handle_incoming(%{
               "type" => "Create",
               "id" => note["id"] <> "/activity",
               "actor" => @author,
               "to" => note["to"],
               "object" => note
             })

    pointer_id
  end

  # the user opens the thread and clicks "Get latest replies", which sends the "fetch_thread" event handled by `Bonfire.Social.Feeds.LiveHandler`
  defp open_thread!(conn, pointer_id) do
    conn
    |> visit("/discussion/#{pointer_id}")
    |> wait_async()
    |> click_button("[data-role=fetch_thread] button", "Get latest replies")
    |> wait_async()
  end

  test "control: the thread is shown with the rows held, and syncing it keeps them", ctx do
    assert {:ok, _} = ActivityPub.Object.get_cached(ap_id: ctx.reply["id"])

    ctx.conn
    |> open_thread!(ctx.root_pointer)
    |> assert_has("[data-object_id='#{ctx.reply_pointer}']", text: "a reply in the thread")
  end

  # Syncing a thread whose posts were pruned must fetch them again: the AP row of the post (with its link to the Bonfire post that Bonfire still holds), and so what it shows.
  test "after the pruner ran, opening the thread fetches the pruned posts again and shows them",
       ctx do
    prune_ap_rows!([
      ctx.root["id"],
      ctx.root["id"] <> "/activity",
      ctx.reply["id"],
      ctx.reply["id"] <> "/activity"
    ])

    session = open_thread!(ctx.conn, ctx.root_pointer)

    assert {:ok, root_row} = ActivityPub.Object.get_cached(ap_id: ctx.root["id"]),
           "the root post was not fetched again"

    assert root_row.pointer_id == ctx.root_pointer

    assert {:ok, reply_row} = ActivityPub.Object.get_cached(ap_id: ctx.reply["id"]),
           "the reply was not fetched again"

    assert reply_row.pointer_id == ctx.reply_pointer

    session
    |> assert_has("[data-object_id='#{ctx.reply_pointer}']", text: "a reply in the thread")
  end
end
