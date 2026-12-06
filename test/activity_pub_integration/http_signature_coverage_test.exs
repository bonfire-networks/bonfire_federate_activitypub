defmodule Bonfire.Federate.ActivityPub.HTTPSignatureCoverageTest do
  @moduledoc """
  What an HTTP signature on a delivery has to cover for it to vouch for the delivery. A signature that covers only the `date` says nothing about the body, so it can be put on any body; one with no `Date` header, or an old one, can be replayed whenever. Such a delivery is not taken as made by the signer.

  The deliveries are real: signed with `HTTPSignatures.sign` by a throwaway RSA key that the sender's actor document carries, and posted as raw JSON to `/pub/shared_inbox`, so the signature, the digest of the body and the date are all checked by the plugs of the inbox. The queued jobs are run, and what each delivery did is read from whether the post it carried is held as vouched for by the HTTP signature (`authenticated: :http_signature`). The control signs `(request-target) host date digest`, as the servers we federate with do, and is stored.
  """
  use Bonfire.Federate.ActivityPub.ConnCase, async: false

  @moduletag :federation

  import Tesla.Mock
  import ActivityPub.Test.Helpers, only: [clear_config: 2]

  alias ActivityPub.Tests.ObanHelpers

  @public "https://www.w3.org/ns/activitystreams#Public"
  @host "localhost"
  @path "/pub/shared_inbox"

  # OTP has ML-DSA only when the OpenSSL it was built against does (3.5 or later); without it the ML-DSA keys and tests are left out
  @mldsa_levels for {alg, type, code} <- [
                      {"ml-dsa-44", :mldsa44, 0x1210},
                      {"ml-dsa-65", :mldsa65, 0x1211},
                      {"ml-dsa-87", :mldsa87, 0x1212}
                    ],
                    type in :crypto.supports(:public_keys),
                    do: {alg, type, code}

  @nodebb_components [
    "@method",
    "@authority",
    "@target-uri",
    "content-type",
    "content-digest",
    "date"
  ]

  setup do
    n = System.unique_integer([:positive])
    signer = "https://sig#{n}.local/users/sam"

    {:ok, pem} = ActivityPub.Safety.Keys.generate_rsa_pem()
    {:ok, private_key, public_key} = ActivityPub.Safety.Keys.keypair_from_pem(pem)

    public_key_pem =
      :public_key.pem_entry_encode(:SubjectPublicKeyInfo, public_key)
      |> then(&:public_key.pem_encode([&1]))

    # the sender's other keys, published as FEP-521a Multikeys in `assertionMethod` with the ids Pixelfed gives them; each is {private key for RFC9421.sign, keyId, alg}
    {ed_public, ed_private} = :crypto.generate_key(:eddsa, :ed25519)

    mldsa =
      for {alg, type, code} <- @mldsa_levels, into: %{} do
        {public, private} = :public_key.generate_key(type)
        {alg, %{private: private, public: public, code: code}}
      end

    multikey = fn fragment, code, raw, encoding, controller ->
      %{
        "id" => signer <> fragment,
        "type" => "Multikey",
        "controller" => controller,
        "publicKeyMultibase" =>
          ActivityPub.Safety.Multibase.encode(
            ActivityPub.Safety.Multibase.encode_varint(code) <> raw,
            encoding
          )
      }
    end

    {foreign_public, foreign_private} = :crypto.generate_key(:eddsa, :ed25519)

    assertion_method =
      [multikey.("#ed25519-key", 0xED, ed_public, :base58btc, signer)] ++
        for {alg, %{public: {_, _, raw}, code: code}} <- mldsa do
          multikey.("##{alg}-key", code, raw, :base58btc, signer)
        end ++
        [
          # listed by the sender, but claiming another actor controls it
          multikey.(
            "#foreign-key",
            0xED,
            foreign_public,
            :base58btc,
            "https://elsewhere.local/users/x"
          )
        ] ++
        for %{public: {_, _, raw}} <- List.wrap(mldsa["ml-dsa-65"]) do
          # the same ML-DSA-65 key again, written base64url: incoming keys are read in either encoding
          multikey.("#ml-dsa-65-key-u", 0x1211, raw, :base64url, signer)
        end

    keys =
      %{
        "ed25519" =>
          {{:ed_pri, :ed25519, ed_public, ed_private}, signer <> "#ed25519-key", "ed25519"},
        "foreign" =>
          {{:ed_pri, :ed25519, foreign_public, foreign_private}, signer <> "#foreign-key",
           "ed25519"}
      }
      |> Map.merge(
        for {alg, %{private: private}} <- mldsa, into: %{} do
          {alg, {private, signer <> "##{alg}-key", alg}}
        end
      )
      |> Map.merge(
        for %{private: private} <- List.wrap(mldsa["ml-dsa-65"]), into: %{} do
          {"ml-dsa-65-u", {private, signer <> "#ml-dsa-65-key-u", "ml-dsa-65"}}
        end
      )

    actor =
      Simulate.actor_json(signer, "sam", %{
        "publicKey" => %{
          "id" => signer <> "#main-key",
          "owner" => signer,
          "publicKeyPem" => public_key_pem
        },
        "assertionMethod" => assertion_method
      })

    mock(fn
      %{method: :get, url: ^signer} -> json(actor)
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
      %{method: :post} -> %Tesla.Env{status: 202, body: ""}
    end)

    {:ok, _} = ActivityPub.Actor.get_cached_or_fetch(ap_id: signer)

    %{signer: signer, private_key: private_key, n: n, keys: keys, actor: actor}
  end

  # a `Create` of a post by the signer, as JSON text
  defp create(signer, n) do
    note_id =
      "#{String.replace(signer, "/users/sam", "")}/notes/#{n}-#{System.unique_integer([:positive])}"

    json =
      Jason.encode!(%{
        "@context" => "https://www.w3.org/ns/activitystreams",
        "id" => note_id <> "/activity",
        "type" => "Create",
        "actor" => signer,
        "to" => [@public],
        "object" => %{
          "id" => note_id,
          "type" => "Note",
          "attributedTo" => signer,
          "content" => "signed #{n}",
          "to" => [@public]
        }
      })

    {note_id, json}
  end

  defp digest(body), do: "SHA-256=" <> Base.encode64(:crypto.hash(:sha256, body))

  defp http_date(seconds_ago \\ 0),
    do:
      DateTime.utc_now()
      |> DateTime.add(-seconds_ago, :second)
      |> Calendar.strftime("%a, %d %b %Y %H:%M:%S GMT")

  # posts `body` with `headers` (a list of {name, value}), signing the ones named in `signed` with the key
  defp deliver(ctx, body, headers, signed) do
    to_sign =
      for {name, value} <- headers, name in signed, into: %{} do
        {String.to_atom(name), value}
      end

    to_sign = Map.put(to_sign, :"(request-target)", "post #{@path}")

    to_sign =
      if "(request-target)" in signed, do: to_sign, else: Map.delete(to_sign, :"(request-target)")

    signature =
      HTTPSignatures.sign(ctx.private_key, ctx.signer <> "#main-key", to_sign)

    # a test conn has no `host` header (Plug keeps it in `conn.host`), a real request does
    conn =
      Enum.reduce(headers, build_conn(), fn
        {"host", value}, conn ->
          %{conn | host: value, req_headers: [{"host", value} | conn.req_headers]}

        {name, value}, conn ->
          put_req_header(conn, name, value)
      end)
      |> put_req_header("signature", signature)
      |> put_req_header("content-type", "application/activity+json")
      |> post(@path, body)

    ObanHelpers.perform_all()
    conn
  end

  # whether the post is held as vouched for by the HTTP signature of the delivery. A delivery that nothing vouches for can still be held (as `:unverified`), so being held says nothing about the signature.
  defp held?(id),
    do: match?({:ok, %{authenticated: :http_signature}}, ActivityPub.Object.get_cached(ap_id: id))

  test "control: a signature over the request target, host, date and digest vouches for the delivery",
       ctx do
    {note_id, body} = create(ctx.signer, ctx.n)

    deliver(
      ctx,
      body,
      [{"host", @host}, {"date", http_date()}, {"digest", digest(body)}],
      ["(request-target)", "host", "date", "digest"]
    )

    assert held?(note_id), "a delivery signed over all of it was not taken"
  end

  test "a signature over the date only does not vouch for the body", ctx do
    {note_id, body} = create(ctx.signer, ctx.n)

    deliver(
      ctx,
      body,
      [{"host", @host}, {"date", http_date()}, {"digest", digest(body)}],
      ["date"]
    )

    refute held?(note_id), "a body that its signature does not cover was taken as the signer's"
  end

  test "a signature over the request target and the date, but not the digest, does not vouch for the body",
       ctx do
    {note_id, body} = create(ctx.signer, ctx.n)

    deliver(
      ctx,
      body,
      [{"host", @host}, {"date", http_date()}, {"digest", digest(body)}],
      ["(request-target)", "host", "date"]
    )

    refute held?(note_id), "a body that its signature does not cover was taken as the signer's"
  end

  test "a delivery with no Date header does not vouch for itself", ctx do
    {note_id, body} = create(ctx.signer, ctx.n)

    deliver(
      ctx,
      body,
      [{"host", @host}, {"digest", digest(body)}],
      ["(request-target)", "host", "digest"]
    )

    refute held?(note_id), "a delivery that could be replayed at any time was taken"
  end

  test "a delivery with a stale Date is not taken", ctx do
    {note_id, body} = create(ctx.signer, ctx.n)

    deliver(
      ctx,
      body,
      [{"host", @host}, {"date", http_date(2 * 24 * 60 * 60)}, {"digest", digest(body)}],
      ["(request-target)", "host", "date", "digest"]
    )

    refute held?(note_id), "a delivery signed two days ago was taken"
  end

  test "control: a signature as Lemmy makes it (hs2019, no created, with content-type) vouches for the delivery",
       ctx do
    {note_id, body} = create(ctx.signer, ctx.n)
    date = http_date()

    to_sign = %{
      "(request-target)": "post #{@path}",
      "content-type": "application/activity+json",
      date: date,
      digest: digest(body),
      host: @host
    }

    signature =
      HTTPSignatures.sign(ctx.private_key, ctx.signer <> "#main-key", to_sign)
      |> String.replace(~s(algorithm="rsa-sha256"), ~s(algorithm="hs2019"))

    conn =
      %{build_conn() | host: @host, req_headers: [{"host", @host}]}
      |> put_req_header("date", date)
      |> put_req_header("digest", digest(body))
      |> put_req_header("signature", signature)
      |> put_req_header("content-type", "application/activity+json")
      |> post(@path, body)

    ObanHelpers.perform_all()
    assert conn.status in [200, 202]
    assert held?(note_id), "a delivery signed as Lemmy signs was not taken"
  end

  # an RFC 9421 delivery, with `Content-Digest` only (no `Digest`), as NodeBB sends it. `components` are the covered ones, `created` the creation time of the signature (nil leaves it out of the parameters), `key` the sender's key to sign with: `:rsa` (its `#main-key`, no `alg`, as before) or a name in `ctx.keys` (with that key's `alg`, as Pixelfed sends it), or `{key name, alg}` to name another algorithm than the key's
  defp deliver_9421(ctx, body, components, created, key \\ :rsa) do
    {private_key, key_id, alg} =
      case key do
        :rsa -> {ctx.private_key, ctx.signer <> "#main-key", nil}
        {name, alg} -> ctx.keys[name] |> put_elem(2, alg)
        name -> ctx.keys[name]
      end

    base = ActivityPub.Web.base_uri()
    date = http_date()
    content_digest = "sha-256=:" <> Base.encode64(:crypto.hash(:sha256, body)) <> ":"

    values = %{
      "@method" => "POST",
      "@scheme" => base.scheme || "https",
      "@authority" => ActivityPub.Utils.authority(base),
      "@path" => @path,
      "content-digest" => content_digest,
      "content-type" => "application/activity+json",
      "date" => date
    }

    {sig_input, sig} =
      HTTPSignatures.RFC9421.sign(private_key, key_id, values,
        components: components,
        created: created || 0,
        alg: alg
      )

    sig_input =
      if created,
        do: sig_input,
        else: String.replace(sig_input, ";created=0", "")

    conn =
      %{build_conn() | host: @host, req_headers: [{"host", @host}]}
      |> put_req_header("date", date)
      |> put_req_header("content-digest", content_digest)
      |> put_req_header("signature-input", sig_input)
      |> put_req_header("signature", sig)
      |> put_req_header("content-type", "application/activity+json")
      |> post(@path, body)

    ObanHelpers.perform_all()
    conn
  end

  test "control: an RFC 9421 signature as NodeBB makes it vouches for the delivery", ctx do
    {note_id, body} = create(ctx.signer, ctx.n)

    deliver_9421(
      ctx,
      body,
      ["@method", "@authority", "@target-uri", "content-type", "content-digest", "date"],
      System.os_time(:second)
    )

    assert held?(note_id), "an RFC 9421 delivery signed over all of it was not taken"
  end

  test "an RFC 9421 signature that does not cover the content digest does not vouch for the body",
       ctx do
    {note_id, body} = create(ctx.signer, ctx.n)

    deliver_9421(ctx, body, ["@method", "@target-uri", "date"], System.os_time(:second))

    refute held?(note_id), "a body that its signature does not cover was taken as the signer's"
  end

  test "an RFC 9421 signature with no created time does not vouch for itself", ctx do
    {note_id, body} = create(ctx.signer, ctx.n)

    deliver_9421(ctx, body, ["@method", "@target-uri", "content-digest"], nil)

    refute held?(note_id), "a delivery that could be replayed at any time was taken"
  end

  test "an RFC 9421 signature with a stale created time is not taken", ctx do
    {note_id, body} = create(ctx.signer, ctx.n)

    deliver_9421(
      ctx,
      body,
      ["@method", "@target-uri", "content-digest"],
      System.os_time(:second) - 2 * 24 * 60 * 60
    )

    refute held?(note_id), "a delivery signed two days ago was taken"
  end

  describe "RFC 9421 signed with a key from the sender's assertionMethod (FEP-521a Multikey), as Pixelfed signs" do
    for name <- ["ed25519"] ++ Enum.map(@mldsa_levels, &elem(&1, 0)) do
      test "control: #{name} vouches for the delivery, and the sender's host is known to verify #{name}",
           ctx do
        host = URI.parse(ctx.signer).host

        # what fetching the sender's actor taught us is forgotten, so what is known after comes from the delivery
        ActivityPub.Instances.put_host_cache(host, :signature_algs, nil)

        {note_id, body} = create(ctx.signer, ctx.n)

        deliver_9421(ctx, body, @nodebb_components, System.os_time(:second), unquote(name))

        assert held?(note_id),
               "an RFC 9421 delivery signed with the sender's #{unquote(name)} key was not taken"

        assert ActivityPub.Safety.HTTP.Signatures.get_signature_algs(host) == [unquote(name)],
               "a host that signs with #{unquote(name)} verifies it, and we'll sign to it with it"
      end
    end

    if Enum.any?(@mldsa_levels, &match?({"ml-dsa-65", _, _}, &1)) do
      test "control: an ML-DSA key published base64url ('u') instead of base58btc vouches for the delivery",
           ctx do
        {note_id, body} = create(ctx.signer, ctx.n)

        deliver_9421(ctx, body, @nodebb_components, System.os_time(:second), "ml-dsa-65-u")

        assert held?(note_id), "a delivery signed with a key written base64url was not taken"
      end

      test "a signature that does not cover the content digest does not vouch for the body",
           ctx do
        {note_id, body} = create(ctx.signer, ctx.n)

        deliver_9421(
          ctx,
          body,
          ["@method", "@target-uri", "date"],
          System.os_time(:second),
          "ml-dsa-65"
        )

        refute held?(note_id),
               "a body that its signature does not cover was taken as the signer's"
      end

      test "a signature with a stale created time is not taken", ctx do
        {note_id, body} = create(ctx.signer, ctx.n)

        deliver_9421(
          ctx,
          body,
          @nodebb_components,
          System.os_time(:second) - 2 * 24 * 60 * 60,
          "ml-dsa-65"
        )

        refute held?(note_id), "a delivery signed two days ago was taken"
      end

      test "an alg other than the key's is not taken", ctx do
        for alg <- ["ml-dsa-44", "ed25519"] do
          {note_id, body} = create(ctx.signer, ctx.n)

          deliver_9421(ctx, body, @nodebb_components, System.os_time(:second), {"ml-dsa-65", alg})

          refute held?(note_id), "an ML-DSA-65 signature naming #{alg} was taken"
        end
      end

      # cavage is RSA only: given an ML-DSA key, OTP would check the signature against a SHA-256 of the signing string, which is no standard algorithm
      test "a cavage signature naming an ML-DSA key is not taken", ctx do
        {note_id, body} = create(ctx.signer, ctx.n)
        {private_key, key_id, _alg} = ctx.keys["ml-dsa-65"]
        date = http_date()

        signature =
          HTTPSignatures.sign(private_key, key_id, %{
            "(request-target)": "post #{@path}",
            date: date,
            digest: digest(body),
            host: @host
          })

        %{build_conn() | host: @host, req_headers: [{"host", @host}]}
        |> put_req_header("date", date)
        |> put_req_header("digest", digest(body))
        |> put_req_header("signature", signature)
        |> put_req_header("content-type", "application/activity+json")
        |> post(@path, body)

        ObanHelpers.perform_all()
        refute held?(note_id), "a cavage signature with an ML-DSA key was taken"
      end
    end

    test "a key the sender lists but says another actor controls is not taken", ctx do
      {note_id, body} = create(ctx.signer, ctx.n)

      deliver_9421(ctx, body, @nodebb_components, System.os_time(:second), "foreign")

      refute held?(note_id), "a delivery signed with a key the sender doesn't control was taken"
    end

    test "a key the sender added after we stored its actor: the actor is fetched again and the key found",
         ctx do
      signer = "https://rotated#{ctx.n}.local/users/sam"
      {ed_public, ed_private} = :crypto.generate_key(:eddsa, :ed25519)
      before = Map.delete(ctx.actor, "assertionMethod") |> Map.put("id", signer)

      added =
        Map.put(before, "assertionMethod", [
          %{
            "id" => signer <> "#ed25519-key",
            "type" => "Multikey",
            "controller" => signer,
            "publicKeyMultibase" =>
              ActivityPub.Safety.Multibase.encode(
                ActivityPub.Safety.Multibase.encode_varint(0xED) <> ed_public,
                :base58btc
              )
          }
        ])

      mock(fn
        %{method: :get, url: ^signer} -> json(before)
        %{method: :get} -> %Tesla.Env{status: 404, body: ""}
      end)

      {:ok, _} = ActivityPub.Actor.get_cached_or_fetch(ap_id: signer)

      mock(fn
        %{method: :get, url: ^signer} -> json(added)
        %{method: :get} -> %Tesla.Env{status: 404, body: ""}
        %{method: :post} -> %Tesla.Env{status: 202, body: ""}
      end)

      ctx = %{
        ctx
        | signer: signer,
          keys: %{
            "ed25519" =>
              {{:ed_pri, :ed25519, ed_public, ed_private}, signer <> "#ed25519-key", "ed25519"}
          }
      }

      {note_id, body} = create(signer, ctx.n)
      deliver_9421(ctx, body, @nodebb_components, System.os_time(:second), "ed25519")

      assert held?(note_id),
             "a delivery signed with a key added since we stored the sender was not taken"
    end
  end

  # `http_signature_algs: [disabled: …]`: an algorithm an advisory discourages can be refused by config, without a release. The per-algorithm controls above show each one is taken by default.
  describe "an algorithm disabled in config" do
    test "an RFC 9421 delivery signed with Ed25519 is not taken", ctx do
      clear_config([:http_signature_algs], prefer: [], disabled: ["ed25519"])
      {note_id, body} = create(ctx.signer, ctx.n)

      deliver_9421(ctx, body, @nodebb_components, System.os_time(:second), "ed25519")

      refute held?(note_id), "a delivery signed with a disabled Ed25519 key was taken"
    end

    if length(@mldsa_levels) == 3 do
      test "an RFC 9421 delivery signed at a disabled ML-DSA level is not taken, and one at another level is",
           ctx do
        clear_config([:http_signature_algs], prefer: [], disabled: ["ml-dsa-44"])
        {note_id, body} = create(ctx.signer, ctx.n)

        deliver_9421(ctx, body, @nodebb_components, System.os_time(:second), "ml-dsa-44")

        refute held?(note_id), "a delivery signed at a disabled ML-DSA level was taken"

        {note_id, body} = create(ctx.signer, ctx.n)
        deliver_9421(ctx, body, @nodebb_components, System.os_time(:second), "ml-dsa-65")

        assert held?(note_id), "a delivery at a level still enabled was not taken"
      end
    end

    test "a cavage delivery signed with RSA is not taken when RSA is disabled", ctx do
      clear_config([:http_signature_algs], prefer: [], disabled: ["rsa-v1_5-sha256"])
      {note_id, body} = create(ctx.signer, ctx.n)

      deliver(
        ctx,
        body,
        [{"host", @host}, {"date", http_date()}, {"digest", digest(body)}],
        ["(request-target)", "host", "date", "digest"]
      )

      refute held?(note_id), "a delivery signed with a disabled RSA key was taken"
    end
  end

  # CID 1.0: `authentication` lists the keys an actor authenticates (signs HTTP requests) with, embedded or by reference to a map elsewhere in the document (§2.2.4). A key that no verification relationship names can't be used.
  describe "RFC 9421 signed with a key the sender names in `authentication`" do
    # a sender whose only Ed25519 key is placed by `place`, which gets the key's Multikey and gives the actor's verification relationships
    defp sender_placing_key(ctx, name, place) do
      signer = "https://#{name}#{ctx.n}.local/users/sam"
      {ed_public, ed_private} = :crypto.generate_key(:eddsa, :ed25519)

      key = %{
        "id" => signer <> "#auth-key",
        "type" => "Multikey",
        "controller" => signer,
        "publicKeyMultibase" =>
          ActivityPub.Safety.Multibase.encode(
            ActivityPub.Safety.Multibase.encode_varint(0xED) <> ed_public,
            :base58btc
          )
      }

      actor =
        ctx.actor
        |> Map.delete("assertionMethod")
        |> Map.put("id", signer)
        |> Map.merge(place.(key))

      mock(fn
        %{method: :get, url: ^signer} -> json(actor)
        %{method: :get} -> %Tesla.Env{status: 404, body: ""}
        %{method: :post} -> %Tesla.Env{status: 202, body: ""}
      end)

      {:ok, _} = ActivityPub.Actor.get_cached_or_fetch(ap_id: signer)

      %{
        ctx
        | signer: signer,
          keys: %{
            "ed25519" =>
              {{:ed_pri, :ed25519, ed_public, ed_private}, signer <> "#auth-key", "ed25519"}
          }
      }
    end

    defp delivered?(ctx) do
      {note_id, body} = create(ctx.signer, ctx.n)
      deliver_9421(ctx, body, @nodebb_components, System.os_time(:second), "ed25519")
      held?(note_id)
    end

    test "a key embedded only in `authentication` vouches for the delivery", ctx do
      ctx = sender_placing_key(ctx, "auth-embedded", &%{"authentication" => [&1]})

      assert delivered?(ctx),
             "a delivery signed with a key embedded in authentication was not taken"
    end

    test "a key in `verificationMethod`, referenced from `authentication`, vouches for the delivery",
         ctx do
      ctx =
        sender_placing_key(
          ctx,
          "auth-referenced",
          &%{"verificationMethod" => [&1], "authentication" => [&1["id"]]}
        )

      assert delivered?(ctx),
             "a delivery signed with a key referenced from authentication was not taken"
    end

    test "a key in `verificationMethod` that no relationship names does not vouch", ctx do
      ctx = sender_placing_key(ctx, "auth-unnamed", &%{"verificationMethod" => [&1]})

      refute delivered?(ctx), "a delivery signed with a key no relationship names was taken"
    end
  end
end
