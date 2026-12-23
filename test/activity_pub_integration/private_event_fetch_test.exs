# native events only exist with `bonfire_gatherings`, which a flavour may not include (its structs then do not compile)
if Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings) do
  defmodule Bonfire.Federate.ActivityPub.PrivateEventFetchTest do
    @moduledoc """
    Who gets a Private (invite-only) event by fetching its AP URL, once inviting someone elsewhere has stored it as an AP object.

    Signature verification is faked as in `Bonfire.Federate.ActivityPub.ArchipelagoSignedFetchTest` (assign `valid_signature: true` and a `keyId` header).
    """
    use Bonfire.Federate.ActivityPub.ConnCase, async: false

    @moduletag :federation

    import Tesla.Mock

    alias Bonfire.Gatherings.Events
    alias Bonfire.Gatherings.RSVPs

    @invitee "https://invited.local/users/ann"
    @outsider "https://outside.local/users/otto"

    setup_all do
      mock_global(fn
        %{method: :get, url: @invitee} ->
          json(Simulate.actor_json(@invitee, "ann"))

        %{method: :get, url: @outsider} ->
          json(Simulate.actor_json(@outsider, "otto"))

        %{method: :get, url: "https://invited.local/.well-known/" <> _} ->
          %Tesla.Env{status: 404, body: ""}

        env ->
          apply(ActivityPub.Test.HttpRequestMock, :request, [env])
      end)

      :ok
    end

    setup do
      # unsigned fetches are not required to be signed, so a refusal is down to the object itself
      previous = Application.get_env(:activity_pub, :reject_unsigned)
      Application.put_env(:activity_pub, :reject_unsigned, false)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:activity_pub, :reject_unsigned),
          else: Application.put_env(:activity_pub, :reject_unsigned, previous)
      end)

      organiser = fake_user!()

      {:ok, invitee} =
        Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_and_create_by_uri(@invitee)

      {:ok, _} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @outsider)

      name = "Private gathering #{System.unique_integer([:positive])}"

      {:ok, event} =
        Events.create(
          current_user: organiser,
          boundary: "mentions",
          membership: "invite_only",
          event_attrs: %{
            post_content: %{name: name},
            time_span: %{
              has_beginning: DateTime.add(DateTime.utc_now(), 3600, :second),
              has_end: DateTime.add(DateTime.utc_now(), 7200, :second)
            }
          }
        )

      assert {:ok, _} = RSVPs.invite(organiser, invitee, event)

      {:ok, %{data: %{"id" => ap_id}}} = ActivityPub.Object.get_cached(pointer: event.id)

      {:ok, path: URI.parse(ap_id).path, name: name}
    end

    defp fetch(path, signed_by \\ nil) do
      build_conn()
      |> put_req_header("accept", "application/activity+json")
      |> sign_as(signed_by)
      |> get(path)
    end

    defp sign_as(conn, nil), do: conn

    defp sign_as(conn, actor_url) do
      conn
      |> assign(:valid_signature, true)
      |> put_req_header("signature", "keyId=\"#{actor_url}\"")
    end

    defp assert_refused(conn, name) do
      assert conn.status in [401, 403, 404]
      refute conn.resp_body =~ name
    end

    test "a guest gets nothing", %{path: path, name: name} do
      path |> fetch() |> assert_refused(name)
    end

    test "someone elsewhere who was not invited gets nothing", %{path: path, name: name} do
      path |> fetch(@outsider) |> assert_refused(name)
    end

    # TODO: signed fetch of non-public objects isn't supported yet, so even the invitee is refused (they have the event from inside the `Invite`)
    test "the invitee is refused too", %{path: path, name: name} do
      conn = fetch(path, @invitee)

      assert conn.status == 401
      refute conn.resp_body =~ name
    end
  end
end
