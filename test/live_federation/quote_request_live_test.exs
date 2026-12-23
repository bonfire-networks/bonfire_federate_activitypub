defmodule Bonfire.Federate.ActivityPub.LiveFederation.QuoteRequestLiveTest do
  @moduledoc """
  A quote that our user makes of a post on a real server, the opposite direction of `quote_accept_live_test.exs`. The account publishes a post that anyone may quote, and our user quotes it by pasting its URL. The server must approve our `QuoteRequest`, the approval must be one that other servers can check, and the server must show our quote as accepted. Then the account removes the quote, and it must stop being one here too. Last, our user deletes their post, and the server must delete its copy.

  It needs an account on the server, and a bore tunnel so the server can fetch our post. The URL and an access token (scopes `read`, `write`, `follow`) go in the git-ignored `.env`, as for `edit_live_test.exs`. `AP_CAPTURE_JSON=1` also records what the server sent, under `fixtures/captured/<host>/`:

      AP_CAPTURE_JSON=1 BORE_PORT=3 just test-federation-live-DRAGONS \\
        extensions/bonfire_federate_activitypub/test/live_federation/quote_request_live_test.exs

  A server whose two variables are not set is skipped. `LIVE_TEST_ACCEPT_WAIT` (seconds, default 600) is how long each step waits for the server.

  ⚠️ It acts as a real person: the account publishes a public test post. That post and our quote of it are deleted when the test ends.
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :live_federation
  # committed data: the tunnelled server fetching back runs outside the test process, so the sandbox transaction would hide our post
  @moduletag db_sandbox: false
  @moduletag capture_log: false

  alias Bonfire.Federate.ActivityPub.Testing.Interop
  alias Bonfire.Federate.ActivityPub.Testing.MastodonApi
  alias Bonfire.Posts
  alias Bonfire.Social.Quotes

  # servers whose API can set who may quote a post, show the `quote.state` of ours, and revoke it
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
    test "#{name}: our quote of a post there is accepted, and removed when its author revokes it" do
      run(unquote(name))
    end
  end

  defp run(name) do
    api = MastodonApi.from_env(name)
    wait = String.to_integer(System.get_env("LIVE_TEST_ACCEPT_WAIT") || "600")

    {:ok, quoted_status} =
      MastodonApi.post_status(api, "Fediverse quote test #{unique()}, will be deleted",
        quote_approval_policy: "public"
      )
      |> ok_or_flunk("publishing a post on #{name}")

    try do
      IO.puts("\n── #{name}: the post to quote is #{quoted_status["uri"]} ──\n")

      quoter = fake_user!()

      # the URL a person would copy from their browser
      assert {:ok, quote_post} =
               Posts.publish(
                 current_user: quoter,
                 post_attrs: %{
                   post_content: %{
                     html_body: "Quoting a post #{unique()} #{quoted_status["url"]}"
                   }
                 },
                 boundary: "public"
               )

      our_status_id =
        try do
          check_quote(name, api, wait, quote_post, quoted_status)
        after
          Bonfire.Social.Objects.delete(quote_post, current_user: quoter)
        end

      # nobody there follows our user, so the server only hears of the deletion because the quoted author was asked
      assert Interop.await_remote(
               fn -> match?({:error, {404, _}}, MastodonApi.status(api, our_status_id)) end,
               seconds: wait
             ),
             "#{name} still has our quote #{wait}s after we deleted it, as status #{our_status_id}"

      IO.puts("our quote is gone from #{name} too")
    after
      # the account is a real person's: the post is deleted, so it leaves their profile
      case MastodonApi.delete_status(api, quoted_status["id"]) do
        {:ok, _} ->
          IO.puts("cleanup: #{name} post deleted")

        other ->
          IO.puts("cleanup FAILED: could not delete the post on #{name}: #{inspect(other)}")
      end
    end
  end

  defp check_quote(name, api, wait, quote_post, quoted_status) do
    quote_ap_id = Interop.outgoing_json(quote_post)["id"] || flunk("no AP id for our quote")
    IO.puts("our quote is #{quote_ap_id}")

    quoted_id =
      Interop.await_pointer(quoted_status["uri"], seconds: wait) ||
        flunk("the post on #{name} was not stored here, so it can't have been quoted")

    # control: we asked, so the quote below is there because the server approved it
    assert Quotes.requested?(quote_post, quoted_id),
           "we did not ask #{name} to approve the quote"

    assert Interop.await(fn -> quoted_ids(quote_post) == [quoted_id] end, seconds: wait),
           "#{name} did not approve our quote within #{wait}s, or we did not match its Accept to our request"

    IO.puts("#{name} approved our quote")

    # fetches the authorization from the server again, as others who see our post do
    assert {:ok, :authorization_verified} =
             Quotes.verify_quote_authorization(quote_post, hd(quoted(quote_post)))

    {:ok, our_status} =
      MastodonApi.resolve_status(api, quote_ap_id)
      |> ok_or_flunk("#{name} could not look up our quote #{quote_ap_id}")

    accepted? =
      Interop.await_remote(
        fn ->
          match?(
            {:ok, %{"quote" => %{"state" => "accepted"}}},
            MastodonApi.status(api, our_status["id"])
          )
        end,
        seconds: wait
      )

    {:ok, shown} = MastodonApi.status(api, our_status["id"]) |> ok_or_flunk("reading our quote")

    IO.puts("#{name} shows our quote as #{inspect(shown["quote"]["state"])}")

    assert accepted?,
           "#{name} does not show our quote as accepted after #{wait}s; it shows: #{inspect(shown["quote"])}"

    assert shown["quote"]["quoted_status"]["id"] == quoted_status["id"]

    {:ok, _} =
      MastodonApi.revoke_quote(api, quoted_status["id"], our_status["id"])
      |> ok_or_flunk("revoking our quote on #{name}")

    assert Interop.await(fn -> quoted_ids(quote_post) == [] end, seconds: wait),
           "our post is still a quote #{wait}s after #{name} revoked it"

    refute Interop.outgoing_json(quote_post)["quoteAuthorization"]

    IO.puts("our post stopped being a quote after #{name} revoked it")

    our_status["id"]
  end

  # read again each time, as the approval and the revocation arrive outside this process
  defp quoted(quote_post) do
    assert {:ok, post} = Posts.read(id(quote_post), skip_boundary_check: true)

    post
    |> repo().preload(:tags, force: true)
    |> Bonfire.Social.Tags.list_tags_quote()
  end

  defp quoted_ids(quote_post), do: quote_post |> quoted() |> Enum.map(&id/1)

  defp ok_or_flunk({:ok, _} = ok, _what), do: ok
  defp ok_or_flunk(other, what), do: flunk("#{what} failed: #{inspect(other)}")

  defp unique, do: System.unique_integer([:positive])
end
