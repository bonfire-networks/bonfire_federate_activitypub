defmodule Bonfire.Federate.ActivityPub.ActorIntegrationTest do
  use Bonfire.Federate.ActivityPub.ConnCase, async: false
  import Tesla.Mock
  import Untangle
  alias Bonfire.Federate.ActivityPub.AdapterUtils
  alias Bonfire.Common

  @remote_instance "https://mocked.local"
  @actor_name "karen@mocked.local"
  @remote_actor @remote_instance <> "/users/karen"
  @remote_actor_url @remote_instance <> "/@karen"
  # `karen` is `discoverable: false`; `kip` is `discoverable: true, indexable: false`;
  # `jo` sends neither property
  @remote_actor_unindexable @remote_instance <> "/users/kip"
  @remote_actor_no_privacy_props @remote_instance <> "/users/jo"
  # `linky` sends its `icon` as an Image whose `url` is a Link object (as 9.dev.bonfire.cafe does)
  # and its `image` as a bare Link
  @remote_actor_link_images @remote_instance <> "/users/linky"
  @link_icon_href @remote_instance <> "/assets/linky_icon.png"
  @link_image_href @remote_instance <> "/assets/linky_banner.jpg"
  @webfinger @remote_instance <>
               "/.well-known/webfinger?resource=acct:" <> @actor_name
  @webfinger @remote_instance <>
               "/.well-known/webfinger?resource=acct%3Akaren%40mocked.local"

  # TODO: move this into fixtures
  setup_all do
    mock_global(fn
      %{method: :get, url: @remote_actor} ->
        json(Simulate.actor_json(@remote_actor))

      %{method: :get, url: @remote_actor_url} ->
        json(Simulate.actor_json(@remote_actor))

      %{method: :get, url: @remote_actor_unindexable} ->
        json(Simulate.actor_json(@remote_actor_unindexable))

      %{method: :get, url: @remote_actor_no_privacy_props} ->
        json(Simulate.actor_json(@remote_actor_no_privacy_props))

      %{method: :get, url: @remote_actor_link_images} ->
        json(
          Simulate.actor_json(@remote_actor_link_images, "linky", %{
            "icon" => %{
              "type" => "Image",
              "url" => %{"type" => "Link", "href" => @link_icon_href, "mediaType" => "image/png"}
            },
            "image" => %{
              "type" => "Link",
              "href" => @link_image_href,
              "mediaType" => "image/jpeg"
            }
          })
        )

      %{method: :get, url: @webfinger} ->
        json(Simulate.webfingered())

      %{method: :get, url: @webfinger2} ->
        json(Simulate.webfingered())

      %{
        method: :get,
        url: "http://mocked.local/.well-known/webfinger?resource=acct:karen@mocked.local"
      } ->
        json(Simulate.webfingered())

      %{
        method: :get,
        url: "https://mocked.local/.well-known/webfinger?resource=https%3A%2F%2Fmocked.local"
      } ->
        %Tesla.Env{status: 404, body: ""}

      %{
        method: :get,
        url: "https://mocked.local/.well-known/nodeinfo"
      } ->
        %Tesla.Env{status: 404, body: ""}

      other ->
        error(other, "mock not configured")
        nil
    end)

    :ok
  end

  # new actors 301 from the username URL to their canonical /pub/<type>/<ULID> URL — follow it
  defp get_actor_json(path) do
    conn = build_conn() |> get(path)

    case conn.status do
      301 -> build_conn() |> get(redirected_to(conn, 301)) |> response(200) |> Jason.decode!()
      _ -> conn |> response(200) |> Jason.decode!()
    end
  end

  test "fetch user from AP API with AP ID" do
    user = fake_user!()

    # we are trying to check for a cacheing bug, so we do this twice
    get_actor_json("/pub/actors/#{user.character.username}")

    ret = get_actor_json("/pub/actors/#{user.character.username}")

    assert ret["preferredUsername"] == user.character.username
    assert ret["name"] =~ user.profile.name
    assert ret["summary"] =~ user.profile.summary
    assert ret["publicKey"]
  end

  # straight to the actor's own id, which for an actor made under the ULID scheme is `/pub/person/<ULID>` rather than its name's URL
  test "fetch user from AP API with friendly URL and Accept header" do
    user = fake_user!()
    actor_id = Bonfire.Common.URIs.canonical_url(user, preload_if_needed: true)

    assert build_conn()
           |> put_req_header("accept", "application/activity+json")
           |> get("/@#{user.character.username}")
           |> redirected_to() == actor_id

    # again with URI encoded to check for a caching bug
    assert build_conn()
           |> put_req_header("accept", "application/activity+json")
           |> get("/%40#{user.character.username}")
           |> redirected_to() == actor_id
  end

  # Lemmy fetches the instance root with an ActivityPub `Accept` after each fetch of one of our actors, to read the site's actor; ours is the service actor, the one nodeinfo names
  for accept <- [
        "application/activity+json",
        ~s(application/ld+json; profile="https://www.w3.org/ns/activitystreams")
      ] do
    test "the instance root fetched with `#{accept}` goes to the service actor" do
      assert {:ok, %{ap_id: service_actor_id}} = ActivityPub.Utils.service_actor()
      # the positive first: the service actor is ours
      assert service_actor_id =~ Bonfire.Common.URIs.base_url()

      assert build_conn()
             |> put_req_header("accept", unquote(accept))
             |> get("/")
             |> redirected_to() == service_actor_id
    end
  end

  # a page that names no actor or object, other than the root, has nothing to send the fetch to: a client that asks first for JSON gets the page as HTML
  test "a page with no actor or object, fetched with an `Accept` that starts with `application/json`, gives the page as HTML" do
    conn =
      build_conn()
      |> put_req_header("accept", "application/json, application/activity+json")
      |> get("/about")

    assert html_response(conn, 200) =~ "<html"
  end

  # ...and a client that asks only for ActivityPub gets a 406, not the page as HTML, nor a 500
  test "a page with no actor or object, fetched with an ActivityPub `Accept`, is not acceptable" do
    conn =
      build_conn()
      |> put_req_header("accept", "application/activity+json")
      |> get("/about")

    assert conn.status == 406
  end

  # an instance may require signatures (as demo.bonfire.cafe does) and Lemmy before 1.0 doesn't sign its fetches, so the actor the root sends it to must be readable unsigned
  describe "when `reject_unsigned` is `:all`" do
    setup do
      previous = Application.get_env(:activity_pub, :reject_unsigned)
      Application.put_env(:activity_pub, :reject_unsigned, :all)
      on_exit(fn -> Application.put_env(:activity_pub, :reject_unsigned, previous) end)
    end

    test "control: a user's actor can't be fetched unsigned" do
      user = fake_user!()

      assert build_conn()
             |> put_req_header("accept", "application/activity+json")
             |> get("/pub/actors/#{user.character.username}")
             |> Map.fetch!(:status) == 401
    end

    test "the service actor the instance root goes to can be fetched unsigned" do
      service_actor_id =
        build_conn()
        |> put_req_header("accept", "application/activity+json")
        |> get("/")
        |> redirected_to()

      conn =
        build_conn()
        |> put_req_header("accept", "application/activity+json")
        |> get(URI.parse(service_actor_id).path)

      assert json_response(conn, 200)["id"] == service_actor_id
    end
  end

  # AS2 Core §2.3: date/time values MUST conform to the RFC3339 `date-time` production, and "an uppercase 'Z' character MUST be used in the absence of a numeric time zone offset".
  # We used to serialise `updated` from a NaiveDateTime (no zone), which made Lemmy (strict RFC3339) reject the WHOLE actor with "premature end of input", breaking every interaction with Lemmy instances, not just group federation.
  test "date fields in the served actor carry a timezone (RFC3339), so strict consumers can parse it" do
    user = fake_user!()
    json = get_actor_json("/pub/actors/#{user.character.username}")

    for field <- ["updated", "published"], value = json[field] do
      assert {:ok, _, _} = DateTime.from_iso8601(value),
             "actor `#{field}` is not RFC3339 with a timezone: #{inspect(value)}"
    end
  end

  # Lemmy rejected our Follow with `ASN.1 error: PEM error: PEM error in pre-encapsulation boundary`
  # — ie. it could not parse the key it fetched from our actor. Strict (Rust rfc7468) parsers accept exactly one well-formed entry, so assert the SERVED JSON carries that, not just our internal value.
  test "the served actor's publicKeyPem is a single well-formed PEM entry" do
    user = fake_user!()
    json = get_actor_json("/pub/actors/#{user.character.username}")

    pem = get_in(json, ["publicKey", "publicKeyPem"])
    assert is_binary(pem), "no publicKeyPem served: #{inspect(json["publicKey"])}"

    assert [{:SubjectPublicKeyInfo, _der, :not_encrypted}] = :public_key.pem_decode(pem),
           "publicKeyPem is not a single SubjectPublicKeyInfo entry: #{inspect(pem)}"

    assert String.starts_with?(pem, "-----BEGIN PUBLIC KEY-----\n"),
           "PEM must open with the exact pre-encapsulation boundary, got: #{inspect(String.slice(pem, 0, 40))}"

    # …and via the CANONICAL ULID url, which is the actor's real ap_id and where a remote's signature keyId points, so it's the document a remote actually parses
    canonical = get_actor_json("/pub/person/#{id(user)}")

    assert get_in(canonical, ["publicKey", "publicKeyPem"]) == pem,
           "the canonical (ULID) actor url serves a different publicKeyPem than the username url"

    assert get_in(canonical, ["publicKey", "id"]) =~ "#main-key"
  end

  test "serves user in AP API with profile fields, taking into account privacy settings" do
    user = fake_user!()

    conn = get_actor_json("/pub/actors/#{user.character.username}")

    # |> IO.inspect

    assert conn["preferredUsername"] == user.character.username
    assert conn["name"] =~ user.profile.name
    assert conn["summary"] =~ user.profile.summary

    assert conn["icon"]["url"] =~ Common.Media.avatar_url(user)
    # no custom banner uploaded → the default/fallback banner is NOT federated
    # (`do_format_actor` uses `banner_url(user, fallback: false)`)
    refute conn["image"]

    assert List.first(conn["attachment"])["value"] =~ user.profile.website

    assert conn["publicKey"]

    assert conn["discoverable"] == true

    assert conn["indexable"] ==
             Bonfire.Common.Extend.module_enabled?(Bonfire.Search.Indexer, user)

    user =
      current_user(
        Bonfire.Common.Settings.put([Bonfire.Me.Users, :undiscoverable], true, current_user: user)
      )

    user =
      current_user(
        Bonfire.Common.Settings.put([Bonfire.Search.Indexer, :modularity], :disabled,
          current_user: user
        )
      )

    conn = get_actor_json("/pub/actors/#{user.character.username}")

    # |> IO.inspect

    assert conn["discoverable"] == false
    assert conn["indexable"] == false
  end

  test "a linked ORCID is federated as a profile field linking to orcid.org" do
    user = fake_user!()
    orcid_url = "https://orcid.org/0000-0002-1825-0097"

    # the same shape the OpenID/ORCID sign-in and link flow uses
    assert {:ok, _} =
             Bonfire.Social.Graph.Aliases.add(
               user,
               {:provider, :orcid, "ORCID",
                Bonfire.OpenID.Client.user_external_url(
                  %{"iss" => "https://orcid.org", "sub" => "0000-0002-1825-0097"},
                  []
                )
                |> elem(1), %{"iss" => "https://orcid.org", "sub" => "0000-0002-1825-0097"}},
               current_user: user
             )

    assert %{path: ^orcid_url} = Bonfire.Files.Media.get_by_path(orcid_url) |> elem(1)

    actor = get_actor_json("/pub/actors/#{user.character.username}")

    values =
      for %{"type" => "PropertyValue", "value" => v} <- actor["attachment"] || [], do: v

    # the field values are rendered as `<a rel="me" href="…">` links
    assert Enum.any?(values, &(&1 =~ ~s(href="#{orcid_url}"))),
           "expected the ORCID URL among the profile field values, got: #{inspect(values)}"
  end

  test "remote actor creation" do
    {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
    # debug(actor)
    assert {:ok, user} = Bonfire.Me.Users.by_username(actor.username)
    # |> debug()
    assert Bonfire.Common.Text.text_only(actor.data["summary"]) =~
             Bonfire.Common.Text.text_only(user.profile.summary)

    assert actor.data["name"] =~ user.profile.name
    # debug(user)
    assert user.profile.icon_id
    assert user.profile.image_id
  end

  test "remote actor with Link-object icon and image gets an avatar and banner" do
    {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor_link_images)
    assert {:ok, user} = Bonfire.Me.Users.by_username(actor.username)

    user = Bonfire.Common.Repo.preload(user, profile: [:icon, :image])

    assert user.profile.icon_id
    assert user.profile.image_id
    assert user.profile.icon.path == @link_icon_href
    assert user.profile.image.path == @link_image_href
  end

  # `by_username/1` doesn't preload settings and `Settings.get` reads them off the struct, so
  # without the preload the privacy assertions below would pass for the wrong reason (missing
  # preload rather than missing write)
  defp fetch_remote_user(ap_id) do
    {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: ap_id)
    {:ok, user} = Bonfire.Me.Users.by_username(actor.username)
    {actor, Bonfire.Common.Repo.preload(user, :settings)}
  end

  # `one_scope_only: true` reads just this user's scope instead of the merged cascade. Without it
  # the indexing assertions could never fail: `config/test.exs` sets `config :bonfire_search,
  # adapter: nil`, and `Bonfire.Search.RuntimeConfig` then forces `modularity: :disabled`
  # instance-wide, so a cascaded get returns `:disabled` for every user in the test env.
  defp own_setting(user, keys),
    do: Bonfire.Common.Settings.get(keys, nil, current_user: user, one_scope_only: true)

  defp undiscoverable(user), do: own_setting(user, [Bonfire.Me.Users, :undiscoverable])
  defp indexer_modularity(user), do: own_setting(user, [Bonfire.Search.Indexer, :modularity])

  test "remote actor discoverability opt-out is preserved" do
    {actor, user} = fetch_remote_user(@remote_actor)

    assert actor.data["discoverable"] == false

    assert true == undiscoverable(user)
  end

  test "remote actor indexing opt-out is preserved" do
    {actor, user} = fetch_remote_user(@remote_actor_unindexable)

    # preconditions: opted out of indexing but stayed discoverable, so this can only pass by
    # reading `indexable` rather than piggybacking on `discoverable`
    assert actor.data["indexable"] == false
    assert actor.data["discoverable"] == true

    assert :disabled == indexer_modularity(user)
    refute undiscoverable(user)
  end

  test "remote actor privacy opt-outs are applied when the actor is updated" do
    {actor, user} = fetch_remote_user(@remote_actor_no_privacy_props)

    # precondition: sent neither property, so nothing was written at creation
    refute actor.data["discoverable"]
    refute actor.data["indexable"]
    refute undiscoverable(user)
    refute indexer_modularity(user)

    # they change their mind on their own server, and we refetch/receive the updated actor
    updated_data = Map.merge(actor.data, %{"discoverable" => false, "indexable" => false})
    assert {:ok, _} = Bonfire.Federate.ActivityPub.Adapter.update_remote_actor(user, updated_data)

    {_actor, user} = fetch_remote_user(@remote_actor_no_privacy_props)

    assert true == undiscoverable(user)
    assert :disabled == indexer_modularity(user)
  end

  # a remote bio arrives as HTML its server already formatted, so it is kept as sent rather than run through our formatter, which links bare URLs and mentions in a local bio. A real TLD, as the formatter does not link a `.local` host
  test "a remote actor's summary is stored as it arrives when the actor is updated" do
    {actor, user} = fetch_remote_user(@remote_actor)
    summary = "<p>Notes at https://example.com/notes</p>"

    assert {:ok, _} =
             Bonfire.Federate.ActivityPub.Adapter.update_remote_actor(
               user,
               Map.put(actor.data, "summary", summary)
             )

    {_actor, user} = fetch_remote_user(@remote_actor)
    assert user.profile.summary == summary
  end

  # our limit on a name's length is for what people type here, so a remote user's server is not refused it, on update as on creation
  test "a remote user's update with a 2-character name is applied" do
    {actor, user} = fetch_remote_user(@remote_actor)

    assert {:ok, _} =
             Bonfire.Federate.ActivityPub.Adapter.update_remote_actor(
               user,
               Map.put(actor.data, "name", "Jo")
             )

    {_actor, user} = fetch_remote_user(@remote_actor)
    assert user.profile.name == "Jo"
  end

  test "can follow pointers to remote actors" do
    {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote_actor)
    assert {:ok, user} = Bonfire.Me.Users.by_username(actor.username)
    assert {:ok, _} = Common.Needles.one(user.id)
  end

  test "fetches an actor by AP ID" do
    {:ok, object} = AdapterUtils.get_by_url_ap_id_or_username(@remote_actor)

    assert object
  end

  test "fetches an actor by friendly URL" do
    {:ok, object} = AdapterUtils.get_by_url_ap_id_or_username(@remote_actor_url)

    assert object
  end

  test "fetches a same actor by friendly URL and AP ID" do
    {:ok, object1} = AdapterUtils.get_by_url_ap_id_or_username(@remote_actor_url)
    {:ok, object2} = AdapterUtils.get_by_url_ap_id_or_username(@remote_actor)

    # assert object1.data == object2.data
    assert object1.id == object2.id
    assert object1.character.id == object2.character.id
    assert object1.profile.id == object2.profile.id
  end

  test "fetches a same actor by AP ID and friendly URL" do
    {:ok, object1} =
      AdapterUtils.get_by_url_ap_id_or_username(@remote_actor)
      |> debug("aa1")

    {:ok, object2} =
      AdapterUtils.get_by_url_ap_id_or_username(@remote_actor_url)
      |> debug("aa2")

    assert object1.id == object2.id
    assert object1.character.id == object2.character.id
    assert object1.profile.id == object2.profile.id
  end

  test "fetches a same actor by webfinger, AP ID and friendly URL" do
    {:ok, object1} = AdapterUtils.get_by_url_ap_id_or_username(@actor_name)

    {:ok, object2} =
      AdapterUtils.get_by_url_ap_id_or_username(@remote_actor) |> info(@remote_actor)

    {:ok, object3} = AdapterUtils.get_by_url_ap_id_or_username(@remote_actor_url)

    assert object1.id == object2.id
    assert object1.character.id == object2.character.id
    assert object1.profile.id == object2.profile.id
    assert object1.id == object3.id
    assert object1.character.id == object3.character.id
    assert object1.profile.id == object3.profile.id
  end

  test "fetches a same actor by AP ID and friendly URL and webfinger" do
    {:ok, object1} = AdapterUtils.get_by_url_ap_id_or_username(@remote_actor)
    {:ok, object2} = AdapterUtils.get_by_url_ap_id_or_username(@remote_actor_url)
    {:ok, object3} = AdapterUtils.get_by_url_ap_id_or_username(@actor_name)

    assert object1.id == object2.id
    assert object1.character.id == object2.character.id
    assert object1.profile.id == object2.profile.id
    assert object1.id == object3.id
    assert object1.character.id == object3.character.id
    assert object1.profile.id == object3.profile.id
  end
end
