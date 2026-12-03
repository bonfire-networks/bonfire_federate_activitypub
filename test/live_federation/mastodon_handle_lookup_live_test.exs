defmodule Bonfire.Federate.ActivityPub.LiveFederation.MastodonHandleLookupLiveTest do
  @moduledoc """
  Live probe: searching for a handle finds the account, on Mastodon servers of several versions (and forks). A server that requires signed fetches (AUTHORIZED_FETCH) answers a signature it can't verify with a 401, which a user sees as "not found", so a failure shows the signature format and algorithms we sign with for that host.

  The handles are public accounts from each server's directory, with the version it reported, as of 2026-12-03. A test failing with "not found" (rather than an error tuple from the fetch) can mean the account has gone.

  Run (the tunnel lets a server that requires signed fetches fetch our instance actor's key back):

      just test-federation-live-DRAGONS extensions/bonfire_federate_activitypub/test/live_federation/mastodon_handle_lookup_live_test.exs
  """
  use Bonfire.Federate.ActivityPub.DataCase, async: false

  @moduletag :live_federation
  # committed data: the tunnelled server, which a remote fetches our keys from, runs outside the test process
  @moduletag db_sandbox: false

  alias Bonfire.Federate.ActivityPub.AdapterUtils
  alias ActivityPub.Safety.HTTP.Signatures, as: SignaturesAdapter

  @handles [
    {"4.6.13", "@afewbugs@social.coop"},
    {"4.7.6", "@neverpanic@chaos.social"},
    {"4.7.6", "@hkrn@mstdn.social"},
    {"4.7.7", "@alvinashcraft@hachyderm.io"},
    {"4.7.7", "@baldur@toot.cafe"},
    {"5.0.0", "@aktualitet@mastodon.social"},
    {"5.0.0", "@snork303@fosstodon.org"},
    {"5.0.0", "@iamusualguy@mas.to"},
    {"5.0.0+glitch", "@cve@infosec.exchange"},
    {"5.0.0+glitch", "@sbeyer@ioc.exchange"},
    {"5.0.0+vivaldimod", "@thomasp@social.vivaldi.net"},
    {"5.1.0-nightly", "@NatureMC@mastodon.online"}
  ]

  setup do
    Process.put(:federating, true)
    {:ok, me: fake_user!()}
  end

  for {version, handle} <- @handles do
    test "searching for #{handle} (Mastodon #{version}) finds the account", %{me: me} do
      handle = unquote(handle)
      host = handle |> String.split("@") |> List.last()

      # the call the search box makes for a handle
      result = AdapterUtils.get_by_url_ap_id_or_username(handle, user_id: id(me))

      assert {:ok, %{id: _}} = result,
             """
             #{handle} was not found: #{inspect(result)}
             we sign to #{host} with format #{inspect(SignaturesAdapter.get_signature_format(host))}, algorithms #{inspect(SignaturesAdapter.get_signature_algs(host))} (none = RSA)
             """
    end
  end
end
