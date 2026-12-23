defmodule Bonfire.Federate.ActivityPub.LiveFederation.QuoteAcceptLiveTest do
  @moduledoc """
  A quote of one of our posts, made on a real server, that our user accepts (GitHub #1803, "Accepted Quote Post showing as Pending in Mastodon"), removes after accepting it, or declines. The account quotes our user's public post, which needs approval, so the server sends us a `QuoteRequest` and shows the quote as pending. Our user answers the way the buttons on the notification do, and the server must then show the quote as accepted, revoked or rejected. `quote_request_live_test.exs` has the opposite direction.

  It needs an account on the server, and a bore tunnel so the server can fetch our post back. The URL and an access token (scopes `read`, `write`, `follow`) go in the git-ignored `.env`, as for `edit_live_test.exs`. `AP_CAPTURE_JSON=1` also records the `QuoteRequest` as it arrived, under `fixtures/captured/<host>/`, for `interop/mastodon_quote_request_ui_test.exs`:

      AP_CAPTURE_JSON=1 BORE_PORT=3 just test-federation-live-DRAGONS \\
        extensions/bonfire_federate_activitypub/test/live_federation/quote_accept_live_test.exs

  A server whose two variables are not set is skipped. `LIVE_TEST_ACCEPT_WAIT` (seconds, default 600) is how long each step waits for the server.

  ⚠️ It acts as a real person: in each of the two tests the account quotes a test post, in a private mention of our user. The quote and the post are deleted when the test ends.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :live_federation
  # committed data: the tunnelled server fetching back runs outside the test process, so the sandbox transaction would hide our post
  @moduletag db_sandbox: false
  @moduletag capture_log: false

  alias Bonfire.Federate.ActivityPub.Testing.Interop
  alias Bonfire.Federate.ActivityPub.Testing.MastodonApi
  alias Bonfire.Social.Quotes

  # servers whose API can post a quote (`quoted_status_id`) and shows its `quote.state`
  @servers ~w(mastodon)

  setup do
    Process.put(:federating, true)
    :ok
  end

  for name <- @servers do
    @tag skip:
           MastodonApi.from_env(name) == nil &&
             "set LIVE_TEST_#{String.upcase(name)}_URL and LIVE_TEST_#{String.upcase(name)}_TOKEN in .env"
    @tag timeout: :timer.minutes(45)
    test "#{name}: a quote of our post that our user accepts shows as accepted there, and as revoked once they remove it" do
      with_waiting_quote(unquote(name), fn context ->
        # what the "Accept quote" button on the notification calls (`Bonfire.Social.Objects.LiveHandler`, `quote_accept`)
        {:ok, _} =
          Quotes.accept(id(context.request), current_user: context.author)
          |> ok_or_flunk("accepting the quote request")

        context.assert_shown_as.("accepted")

        # what removing the quote later calls (`quote_remove`)
        {:ok, _} =
          Quotes.reject_quote(context.quote_post_id, id(context.post),
            current_user: context.author
          )
          |> ok_or_flunk("removing the accepted quote")

        context.assert_shown_as.("revoked")
      end)
    end

    @tag skip:
           MastodonApi.from_env(name) == nil &&
             "set LIVE_TEST_#{String.upcase(name)}_URL and LIVE_TEST_#{String.upcase(name)}_TOKEN in .env"
    @tag timeout: :timer.minutes(45)
    test "#{name}: a quote of our post that our user declines shows as rejected there" do
      with_waiting_quote(unquote(name), fn context ->
        # what the notification's decline button calls (`quote_reject`)
        {:ok, _} =
          Quotes.reject(id(context.request), current_user: context.author)
          |> ok_or_flunk("declining the quote request")

        context.assert_shown_as.("rejected")
      end)
    end
  end

  # the account quotes our user's post, `answer` is called once the request has reached our user, and both posts are deleted at the end
  defp with_waiting_quote(name, answer) do
    api = MastodonApi.from_env(name)
    wait = String.to_integer(System.get_env("LIVE_TEST_ACCEPT_WAIT") || "600")

    author = fake_user!()

    assert {:ok, post} =
             Bonfire.Posts.publish(
               current_user: author,
               post_attrs: %{post_content: %{html_body: "<p>Bonfire quote probe #{unique()}</p>"}},
               boundary: "public"
             )

    try do
      post_ap_id = Interop.outgoing_json(post)["id"] || flunk("no AP id for the post")
      IO.puts("\n── #{name}: our post is #{post_ap_id} ──\n")

      {:ok, quoted} =
        MastodonApi.resolve_status(api, post_ap_id)
        |> ok_or_flunk("#{name} could not look up #{post_ap_id}")

      since = DateTime.utc_now()

      # a private mention, so that only our server gets it: a public quote goes to every server where the account has a follower, and they all fetch our post, which is too much for the test's database connections and leaves copies that our deletion doesn't reach. Mastodon only allows it when the quoted author is mentioned.
      {:ok, quote_status} =
        MastodonApi.post_status(
          api,
          "@#{author.character.username}@#{URI.parse(post_ap_id).host} Quoting a Bonfire post #{unique()}",
          quoted_status_id: quoted["id"],
          visibility: "direct"
        )
        |> ok_or_flunk("posting a quote of #{post_ap_id} on #{name}")

      try do
        IO.puts(
          "#{name} made the quote #{quote_status["uri"]}, state: #{inspect(quote_status["quote"]["state"])}"
        )

        # control: the server waits for us, so "accepted" below is our Accept's doing
        assert quote_status["quote"]["state"] == "pending",
               "#{name} did not ask us before quoting: #{inspect(quote_status["quote"])}"

        Interop.await_incoming([type: "QuoteRequest", about: post_ap_id],
          seconds: wait,
          since: since
        ) || flunk("no QuoteRequest from #{name} reached us within #{wait}s")

        quote_post_id =
          Interop.await_pointer(quote_status["uri"], seconds: wait) ||
            flunk("the quoting post #{quote_status["uri"]} was not stored within #{wait}s")

        {:ok, request} =
          Quotes.requested(quote_post_id, post)
          |> ok_or_flunk("control: the quote should be waiting for our user's approval")

        answer.(%{
          author: author,
          post: post,
          request: request,
          quote_post_id: quote_post_id,
          assert_shown_as: &assert_shown_as(name, api, quote_status["id"], &1, wait)
        })

        # before the quote is deleted, as that is how we know that the server has our post: nobody there follows our user
        Bonfire.Social.Objects.delete(post, current_user: author)

        assert Interop.await_remote(
                 fn -> match?({:error, {404, _}}, MastodonApi.status(api, quoted["id"])) end,
                 seconds: wait
               ),
               "#{name} still has our post #{wait}s after we deleted it, as status #{quoted["id"]}"

        IO.puts("our post is gone from #{name} too")
      after
        # the account is a real person's: the quote is deleted, so it leaves their profile
        case MastodonApi.delete_status(api, quote_status["id"]) do
          {:ok, _} ->
            IO.puts("cleanup: #{name} quote deleted")

          other ->
            IO.puts("cleanup FAILED: could not delete the quote on #{name}: #{inspect(other)}")
        end
      end
    after
      # when something failed before it was deleted above
      with {:ok, post} <- Bonfire.Posts.read(id(post), current_user: author) do
        Bonfire.Social.Objects.delete(post, current_user: author)
      end
    end
  end

  defp assert_shown_as(name, api, quote_status_id, state, wait) do
    shown? =
      Interop.await_remote(
        fn ->
          match?(
            {:ok, %{"quote" => %{"state" => ^state}}},
            MastodonApi.status(api, quote_status_id)
          )
        end,
        seconds: wait
      )

    IO.puts("#{name} shows the quote as #{if shown?, do: state, else: "STILL NOT #{state}"}")

    assert shown?,
           "#{name} still does not show the quote as #{state} after #{wait}s, so our answer did not arrive or was not matched to the quote; it shows: #{inspect(MastodonApi.status(api, quote_status_id))}"
  end

  defp ok_or_flunk({:ok, _} = ok, _what), do: ok
  defp ok_or_flunk(other, what), do: flunk("#{what} failed: #{inspect(other)}")

  defp unique, do: System.unique_integer([:positive])
end
