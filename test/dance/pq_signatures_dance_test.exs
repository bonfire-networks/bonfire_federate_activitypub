defmodule Bonfire.Federate.ActivityPub.Dance.PQSignaturesTest do
  @moduledoc """
  RFC 9421 HTTP signatures with Ed25519 and post-quantum ML-DSA keys across a real federation: the local instance (A) delivers a post to the test instance (B), signed with the key A chooses from what it knows B verifies, and B checks it against the Multikey A publishes.

  What B shows: the post is stored as vouched for by the HTTP signature (`authenticated: :http_signature`), and the signature B verified it with names the key A chose (`alg` and `keyId`, reported by a patch over `HTTPSignatures.RFC9421.verify/3` that calls the real one). What B learns about A's host can't show that: B also reads the Multikeys A's actor publishes.

  Both instances run in one VM, so the ML-DSA level setting is the sender's and the receiver's alike; only the sender's matters here. What A knows about B is set in the host cache, under B's host, which is not B's knowledge about A (under A's host). Object integrity proofs are off, so the HTTP signature is what vouches for the post.
  """
  use Bonfire.Federate.ActivityPub.SharedDataDanceCase, async: false
  use Repatch.ExUnit

  @moduletag :test_instance

  import Bonfire.Federate.ActivityPub.SharedDataDanceCase

  alias ActivityPub.Instances
  alias ActivityPub.Object
  alias ActivityPub.Safety.HTTP.Signatures, as: SignaturesAdapter
  alias Bonfire.Common.TestInstanceRepo
  alias Bonfire.Federate.ActivityPub.AdapterUtils
  alias Bonfire.Posts
  alias Bonfire.Social.Graph.Follows

  # OTP has ML-DSA only when the OpenSSL it was built against does (3.5 or later). The tag only when it lacks it: `--exclude skip` excludes on the tag being there, whatever its value.
  if :mldsa87 not in :crypto.supports(:public_keys), do: @moduletag(:skip)

  # {name, A's ML-DSA level, the algorithms A knows B verifies, the alg A signs with (nil: RSA), A's `http_signature_algs: [prefer: …]`}
  @deliveries [
    {"ML-DSA-44 to a host that verifies every level", "ml-dsa-44",
     ["ml-dsa-44", "ml-dsa-65", "ml-dsa-87"], "ml-dsa-44", []},
    {"ML-DSA-65 to a host that verifies every level", "ml-dsa-65",
     ["ml-dsa-44", "ml-dsa-65", "ml-dsa-87"], "ml-dsa-65", []},
    {"ML-DSA-87 to a host that verifies every level", "ml-dsa-87",
     ["ml-dsa-44", "ml-dsa-65", "ml-dsa-87"], "ml-dsa-87", []},
    {"a level after ours, the only one the host verifies", "ml-dsa-44", ["ml-dsa-65"],
     "ml-dsa-65", []},
    {"Ed25519, preferred, to a host that verifies only Ed25519", "ml-dsa-44", ["ed25519"],
     "ed25519", ["ed25519"]},
    {"RSA to a host that verifies only Ed25519, which is not signed with by default", "ml-dsa-44",
     ["ed25519"], nil, []},
    {"RSA to a host whose algorithms we don't know", "ml-dsa-44", [], nil, []}
  ]

  setup context do
    restore =
      for key <- [:pq_signature_level, :sign_object_integrity_proofs] do
        {key, Application.get_env(:activity_pub, key)}
      end

    # dance runs start no ActivityPub cache (`disable_cache` in config/test.exs), and the host cache is where what a host verifies is learned, so this module starts that one for each test; its keys are per host, so A's knowledge of B and B's of A don't mix. ExUnit stops it after the test.
    if not ActivityPub.Utils.cache_running?(:ap_host_cache),
      do:
        start_supervised!(%{
          id: :ap_host_cache,
          start: {Cachex, :start_link, [:ap_host_cache, []]}
        })

    clean_slate(context)
    Application.put_env(:activity_pub, :sign_object_integrity_proofs, false)

    on_exit(fn ->
      for {key, value} <- restore do
        if is_nil(value),
          do: Application.delete_env(:activity_pub, key),
          else: Application.put_env(:activity_pub, key, value)
      end
    end)

    local_host = ActivityPub.Utils.authority(context[:local][:canonical_url])
    remote_host = ActivityPub.Utils.authority(context[:remote][:canonical_url])

    assert is_binary(local_host) and is_binary(remote_host) and local_host != remote_host,
           "the two instances' hosts: #{inspect({context[:local][:canonical_url], local_host, context[:remote][:canonical_url], remote_host})}"

    %{local_host: local_host, remote_host: remote_host}
  end

  # A's level, and what A knows B verifies; and B starts knowing nothing of what A signs with
  defp given(context, level, algs, prefer \\ []) do
    Application.put_env(:activity_pub, :pq_signature_level, level)
    Application.put_env(:activity_pub, :http_signature_algs, prefer: prefer, disabled: [])

    Instances.put_host_cache(context.remote_host, :signature_format, :rfc9421)
    Instances.delete_host_cache(context.remote_host, :signature_algs)
    SignaturesAdapter.maybe_put_signature_algs(context.remote_host, algs)

    Instances.delete_host_cache(context.local_host, :signature_algs)

    # the precondition: what A knows about B is what was given, so a key other than the expected one is A's choice, not missing knowledge
    assert SignaturesAdapter.get_signature_format(context.remote_host) == :rfc9421
    assert Enum.sort(SignaturesAdapter.get_signature_algs(context.remote_host)) == Enum.sort(algs)
  end

  # B follows `user` on A, so what `user` posts is delivered to B's inbox
  defp remote_follows(context, user_canonical_url) do
    TestInstanceRepo.apply(fn ->
      assert {:ok, local_on_remote} =
               AdapterUtils.get_or_fetch_and_create_by_uri(user_canonical_url)

      assert {:ok, _follow} = Follows.follow(context[:remote][:user], local_on_remote)
    end)
  end

  defp publish_public(user, text) do
    {:ok, post} =
      Posts.publish(
        current_user: user,
        post_attrs: %{post_content: %{html_body: text}},
        boundary: "public"
      )

    Bonfire.Common.URIs.canonical_url(post, preload_if_needed: true)
  end

  # every RFC 9421 signature checked from now on, in either instance, is reported to the test as {:verified, alg, keyId, result}
  defp report_verifications do
    test_pid = self()

    # global: B checks the signature in the process handling its inbox request, which `:shared` doesn't reach
    Repatch.patch(HTTPSignatures.RFC9421, :verify, [mode: :global], fn headers, signature, key ->
      result = Repatch.real(HTTPSignatures.RFC9421, :verify, [headers, signature, key])
      send(test_pid, {:verified, signature["algorithm"], signature["keyId"], result})
      result
    end)

    drain_verifications()
  end

  defp drain_verifications do
    receive do
      {:verified, _, _, _} -> drain_verifications()
    after
      0 -> :ok
    end
  end

  # every {alg, keyId, result} reported since the last drain
  defp verifications(acc \\ []) do
    receive do
      {:verified, alg, key_id, result} -> verifications([{alg, key_id, result} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # how B stored the post, and the {alg, keyId fragment} of the sender's signatures that verified
  defp received(ap_id, sender) do
    {:ok, sender_actor} = ActivityPub.Actor.get_cached(pointer: sender)
    sender_id = sender_actor.data["id"]

    authenticated =
      TestInstanceRepo.apply(fn ->
        assert {:ok, %Object{authenticated: authenticated}} = Object.get_cached(ap_id: ap_id)
        authenticated
      end)

    all = verifications()

    verified =
      for {alg, key_id, true} <- all,
          [^sender_id, fragment] <- [String.split(key_id || "", "#", parts: 2)],
          uniq: true,
          do: {alg, fragment}

    if verified == [],
      do: flunk("no verified signature by #{sender_id}; all checked: #{inspect(all)}")

    {authenticated, verified}
  end

  for {name, level, algs, alg, prefer} <- @deliveries do
    @tag :test_instance
    @tag level: level
    @tag algs: algs
    @tag alg: alg
    @tag prefer: prefer
    test "a post signed with #{name} is verified by the other instance", context do
      remote_follows(context, context[:local][:canonical_url])
      given(context, context[:level], context[:algs], context[:prefer])
      report_verifications()

      url = publish_public(context[:local][:user], "signed with #{unquote(name)}")

      key = if context[:alg], do: {context[:alg], "#{context[:alg]}-key"}, else: {nil, "main-key"}
      assert received(url, context[:local][:user]) == {:http_signature, [key]}
    end
  end

  @tag :test_instance
  test "the first ML-DSA delivery after the other instance stored our actor: it fetches the actor again and finds the new key",
       context do
    # a user B fetches before it has any ML-DSA key
    late = fancy_fake_user!("PQLate")
    user = late[:user]
    canonical_url = late[:canonical_url]
    remote_follows(context, canonical_url)

    TestInstanceRepo.apply(fn ->
      {:ok, %{data: data}} = ActivityPub.Actor.get_cached(ap_id: canonical_url)

      refute Enum.any?(List.wrap(data["assertionMethod"]), &(&1["id"] =~ "#ml-dsa")),
             "B holds A's actor from before it had an ML-DSA key, or this test shows nothing"
    end)

    given(context, "ml-dsa-44", ["ml-dsa-44"])
    report_verifications()

    url = publish_public(user, "the first ML-DSA delivery")

    assert received(url, user) == {:http_signature, [{"ml-dsa-44", "ml-dsa-44-key"}]}
  end
end
