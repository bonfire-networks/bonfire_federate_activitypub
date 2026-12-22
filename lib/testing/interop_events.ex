# dev/test-only, like `Testing.Interop`: not compiled into prod releases at all, and native events only exist with `bonfire_gatherings`, which a flavour may not include
if Application.compile_env(:bonfire, :env) in [:test, :dev] and
     Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings) do
  defmodule Bonfire.Federate.ActivityPub.Testing.Interop.Events do
    @moduledoc """
    Event and RSVP interop probes, on top of `Bonfire.Federate.ActivityPub.Testing.Interop`: small clients that act as a person on a Mobilizon, Friendica or Gancio server, and the probes of our side.

    A client is made from `LIVE_TEST_<SERVER>_URL`, `LIVE_TEST_<SERVER>_USER` and `LIVE_TEST_<SERVER>_PASSWORD` (`SERVER` is `MOBILIZON`, `FRIENDICA` or `GANCIO`, kept in the git-ignored `.env`):

        alias Bonfire.Federate.ActivityPub.Testing.Interop.Events

        mobilizon = Events.client(:mobilizon)
        {:ok, theirs} = Events.create_remote_event(mobilizon, %{title: "Probe", join: :open})
        me = Bonfire.Federate.ActivityPub.Testing.Interop.local_user("myuser")
        {:ok, event} = Events.fetch_event(theirs.ap_id)
        Bonfire.Gatherings.RSVPs.answer(me, event, :going)

    It acts as a real person: the events it creates are visible to whoever can see that account's events, and are not deleted afterwards (use `delete_remote_event/2`).
    """
    use Bonfire.Common.Utils
    use Bonfire.Common.Repo
    import Untangle

    alias ActivityPub.Object
    alias Bonfire.Common.HTTP
    alias Bonfire.Federate.ActivityPub.Testing.Interop
    alias Bonfire.Gatherings.Event
    alias Bonfire.Gatherings.EventPresets
    alias Bonfire.Gatherings.Events, as: NativeEvents

    # not inspected, so a failing assertion never prints a password, token or cookie
    @derive {Inspect, only: [:server, :base]}
    defstruct [:server, :base, :user, :password, :auth, :profile]

    @type t :: %__MODULE__{server: :mobilizon | :friendica | :gancio, base: String.t()}

    @servers [:mobilizon, :friendica, :gancio]
    @activity_json "application/activity+json"

    # ------------------------------------------------------------------
    # clients
    # ------------------------------------------------------------------

    @doc "Whether all three `LIVE_TEST_<SERVER>_*` variables of `server` are set (a blank one counts as unset), so a test can skip itself. Does not contact the server."
    def configured?(server) when server in @servers, do: env(server) != nil

    @doc """
    The logged-in client for `server` (`:mobilizon`, `:friendica` or `:gancio`), or `nil` when it is not configured. Raises when the login is refused, without naming the credentials.

    Logs in once per VM and reuses the session, as Mobilizon limits `login` per IP and per email. A session that expired is not renewed: restart the VM (or `forget/1`).
    """
    def client(server) when server in @servers do
      key = {__MODULE__, server}

      case :persistent_term.get(key, nil) do
        nil ->
          with %{url: url, user: user, password: password} <- env(server) do
            client =
              %__MODULE__{
                server: server,
                base: String.trim_trailing(url, "/"),
                user: user,
                password: password
              }
              |> login!()

            :persistent_term.put(key, client)
            client
          end

        client ->
          client
      end
    end

    @doc "Drops the cached session of `server`, so the next `client/1` logs in again."
    def forget(server), do: :persistent_term.erase({__MODULE__, server})

    defp env(server) do
      key = server |> to_string() |> String.upcase()

      values =
        Map.new([url: "URL", user: "USER", password: "PASSWORD"], fn {field, suffix} ->
          {field, System.get_env("LIVE_TEST_#{key}_#{suffix}")}
        end)

      if Enum.any?(Map.values(values), &(&1 in [nil, ""])), do: nil, else: values
    end

    defp login!(%{server: :mobilizon} = client) do
      case graphql(
             client,
             "mutation($email: String!, $password: String!) { login(email: $email, password: $password) { accessToken } }",
             %{email: client.user, password: client.password}
           ) do
        {:ok, %{"login" => %{"accessToken" => token}}} ->
          client = %{client | auth: {"authorization", "Bearer #{token}"}}

          {:ok, %{"loggedUser" => %{"defaultActor" => actor}}} =
            graphql(
              client,
              "query { loggedUser { defaultActor { id url preferredUsername } } }"
            )

          %{client | profile: %{id: actor["id"], url: actor["url"]}}

        {:error, reason} ->
          raise "could not log in to Mobilizon: #{inspect(reason)}"
      end
    end

    defp login!(%{server: :friendica} = client) do
      client = %{
        client
        | auth: {"authorization", "Basic " <> Base.encode64("#{client.user}:#{client.password}")}
      }

      case get(client, "/api/v1/accounts/verify_credentials") do
        {:ok, %{"id" => id, "url" => url}} -> %{client | profile: %{id: id, url: url}}
        other -> raise "could not log in to Friendica: #{inspect(other)}"
      end
    end

    defp login!(%{server: :gancio} = client) do
      body = Jason.encode!(%{email: client.user, password: client.password})

      case HTTP.request(:post, client.base <> "/api/login", body, [
             {"content-type", "application/json"},
             {"accept", "application/json"}
           ]) do
        {:ok, %{status: status, headers: headers}} when status in 200..299 ->
          cookie =
            headers
            |> Enum.filter(fn {name, _} -> String.downcase(name) == "set-cookie" end)
            |> Enum.map_join("; ", fn {_, value} -> value |> String.split(";") |> hd() end)

          if cookie == "", do: raise("Gancio's login set no session cookie")

          %{client | auth: {"cookie", cookie}, profile: %{id: nil, url: nil}}

        {:ok, %{status: status}} ->
          raise "could not log in to Gancio: HTTP #{status}"

        {:error, reason} ->
          raise "could not log in to Gancio: #{inspect(reason)}"
      end
    end

    # ------------------------------------------------------------------
    # creating and deleting events on the remote
    # ------------------------------------------------------------------

    @doc """
    Creates a test event on the remote, starting in a week and lasting two hours, and gives `{:ok, %{ap_id:, id:, uuid:, title:, starts:, ends:, place:, online_url:}}` (`ap_id` is what we fetch).

    `attrs`: `:title` (required), `:description`, `:place` (a name), `:address`, `:online_url`, `:image` (a PNG or JPEG as `%{path:, filename:}`, eg. `Bonfire.Files.Simulation.image_file/0`), and per server:

    - Mobilizon: `:join` (`:open`, the default, or `:ask`). It has no event visible to chosen people only for a personal profile (`PUBLIC` and `UNLISTED` can both be fetched by anyone with the link).
    - Friendica: `:allow` (a list of contact ids, see `account_id/2`) makes the event private to them. `:online_url` and `:image` have no field there, so the link goes in the description and the image is ignored. `:join` does nothing.
    - Gancio: `draft: true` makes it unpublished. `:join` does nothing, as Gancio takes no answers.
    """
    def create_remote_event(%__MODULE__{} = client, attrs) do
      starts =
        DateTime.utc_now() |> DateTime.add(7 * 24 * 3600, :second) |> DateTime.truncate(:second)

      attrs =
        Map.merge(
          %{
            description: "A Bonfire interop test event, safe to ignore.",
            place: "Grand Place",
            address: "Grand Place, Brussels",
            online_url: "https://example.com/bonfire-interop",
            starts: starts,
            ends: DateTime.add(starts, 7200, :second)
          },
          Map.new(attrs)
        )

      with {:ok, created} <- create_remote(client, attrs) do
        {:ok,
         Map.merge(
           Map.take(attrs, [:title, :starts, :ends, :place, :online_url]),
           created
         )}
      end
    end

    # Mobilizon takes a file only as a multipart upload, named by the `media.file` variable
    defp create_remote(%{server: :mobilizon} = client, attrs) do
      mutation = """
      mutation($title: String!, $description: String!, $beginsOn: DateTime!, $endsOn: DateTime, $organizerActorId: ID!, $joinOptions: EventJoinOptions, $onlineAddress: String, $physicalAddress: AddressInput, $picture: MediaInput) {
        createEvent(title: $title, description: $description, beginsOn: $beginsOn, endsOn: $endsOn, organizerActorId: $organizerActorId, joinOptions: $joinOptions, visibility: PUBLIC, onlineAddress: $onlineAddress, physicalAddress: $physicalAddress, picture: $picture) { id uuid url }
      }
      """

      variables = %{
        title: attrs.title,
        description: attrs.description,
        beginsOn: DateTime.to_iso8601(attrs.starts),
        endsOn: DateTime.to_iso8601(attrs.ends),
        organizerActorId: client.profile.id,
        joinOptions: if(attrs[:join] == :ask, do: "RESTRICTED", else: "FREE"),
        onlineAddress: attrs.online_url,
        physicalAddress: %{description: attrs.place, street: attrs.address},
        picture: attrs[:image] && %{media: %{name: "banner", file: "banner"}}
      }

      with {:ok, %{"createEvent" => %{"url" => url} = event}} <-
             graphql(client, mutation, variables, attrs[:image]) do
        {:ok, %{ap_id: url, id: event["id"], uuid: event["uuid"]}}
      end
    end

    # `event_create` gives no URI, so the event is found by its name in the account's own list
    defp create_remote(%{server: :friendica} = client, attrs) do
      params = %{
        name: attrs.title,
        desc: "#{attrs.description}\n#{attrs.online_url}",
        start_time: DateTime.to_iso8601(attrs.starts),
        end_time: DateTime.to_iso8601(attrs.ends),
        place: "#{attrs.place}, #{attrs.address}",
        publish: 1,
        allow_cid: Enum.map_join(List.wrap(attrs[:allow]), &"<#{&1}>")
      }

      with {:ok, _} <- post_form(client, "/api/friendica/event_create.json", params),
           {:ok, listed} <- get(client, "/api/friendica/events.json", count: 200),
           events = if(is_map(listed), do: listed["events"] || [], else: listed),
           %{"uri" => uri, "id" => id} <-
             Enum.find(events, &(&1["name"] == attrs.title)) || {:error, :not_listed} do
        {:ok, %{ap_id: uri, id: id, uuid: nil}}
      end
    end

    defp create_remote(%{server: :gancio} = client, attrs) do
      fields =
        [
          {"title", attrs.title},
          {"description", attrs.description},
          {"start_datetime", to_string(DateTime.to_unix(attrs.starts))},
          {"end_datetime", to_string(DateTime.to_unix(attrs.ends))},
          {"place_name", attrs.place},
          {"place_address", attrs.address},
          {"online_locations[]", attrs.online_url},
          {"tags[]", "bonfireinterop"},
          {"is_visible", to_string(!attrs[:draft])}
        ]

      multipart =
        Enum.reduce(fields, Tesla.Multipart.new(), fn {name, value}, multipart ->
          Tesla.Multipart.add_field(multipart, name, value)
        end)
        |> add_image("image", attrs[:image])

      with {:ok, %{"id" => id} = event} <-
             request(client, :post, "/api/events", multipart, []) do
        {:ok, %{ap_id: "#{client.base}/federation/m/#{id}", id: id, uuid: event["slug"]}}
      end
    end

    @doc "Deletes an event made with `create_remote_event/2`. Friendica and Gancio delete by their own id, Mobilizon by `deleteEvent`."
    def delete_remote_event(%__MODULE__{server: :mobilizon} = client, %{id: id}),
      do:
        graphql(client, "mutation($id: ID!) { deleteEvent(eventId: $id) { id } }", %{
          id: id
        })

    def delete_remote_event(%__MODULE__{server: :friendica} = client, %{id: id}),
      do: post_form(client, "/api/friendica/event_delete.json", %{id: id})

    def delete_remote_event(%__MODULE__{server: :gancio} = client, %{id: id}),
      do: request(client, :delete, "/api/events/#{id}", "", [])

    # ------------------------------------------------------------------
    # Mobilizon
    # ------------------------------------------------------------------

    @doc """
    Mobilizon's `interact(uri)`: makes the server fetch (with its own signed request) the event at `uri`, and gives `{:ok, event}` with its `id`, `uuid`, `url`, `title`, `beginsOn`, `endsOn`, `joinOptions`, `onlineAddress`, `physicalAddress` and `picture`, or `{:error, reason}` when it can get none. Only a public or unlisted event can be found this way.
    """
    def interact(%__MODULE__{server: :mobilizon} = client, uri) do
      query = """
      query($uri: String!) {
        interact(uri: $uri) {
          url
          ... on Event { id uuid title beginsOn endsOn joinOptions onlineAddress physicalAddress { description street } picture { url } }
        }
      }
      """

      case graphql(client, query, %{uri: uri}) do
        {:ok, %{"interact" => %{"id" => _} = event}} -> {:ok, event}
        {:ok, other} -> {:error, {:no_event, other}}
        error -> error
      end
    end

    @doc "Joins the Mobilizon event (the `id` from `interact/2`) as the account's default profile, giving `{:ok, %{\"id\", \"role\"}}`."
    def join_event(%__MODULE__{server: :mobilizon} = client, event_id) do
      with {:ok, %{"joinEvent" => participant}} <-
             graphql(
               client,
               "mutation($eventId: ID!, $actorId: ID!) { joinEvent(eventId: $eventId, actorId: $actorId) { id role } }",
               %{eventId: event_id, actorId: client.profile.id}
             ),
           do: {:ok, participant}
    end

    @doc "Leaves a Mobilizon event the account joined."
    def leave_event(%__MODULE__{server: :mobilizon} = client, event_id),
      do:
        graphql(
          client,
          "mutation($eventId: ID!, $actorId: ID!) { leaveEvent(eventId: $eventId, actorId: $actorId) { id } }",
          %{eventId: event_id, actorId: client.profile.id}
        )

    @doc "The account's own participation in the event (its `role`, eg. `PARTICIPANT`, `NOT_APPROVED` or `REJECTED`), as the server records it, or nil when it has none (also on a failed read)."
    def my_role(%__MODULE__{server: :mobilizon} = client, event_id) do
      query = """
      query($actorId: ID!, $eventId: ID) { person(id: $actorId) { participations(eventId: $eventId) { elements { role } } } }
      """

      case graphql(client, query, %{actorId: client.profile.id, eventId: event_id}) do
        {:ok, %{"person" => %{"participations" => %{"elements" => [%{"role" => role} | _]}}}} ->
          role

        _ ->
          nil
      end
    end

    @doc "The participants of an event the account organises (Mobilizon shows them to nobody else), each with `id`, `role` (eg. `PARTICIPANT`, `NOT_APPROVED`) and `actor`. Only the first 50."
    def participants(%__MODULE__{server: :mobilizon} = client, uuid) do
      query = """
      query($uuid: UUID!) { event(uuid: $uuid) { participants(page: 1, limit: 50) { elements { id role actor { url preferredUsername domain } } } } }
      """

      case graphql(client, query, %{uuid: uuid}) do
        {:ok, %{"event" => %{"participants" => %{"elements" => elements}}}} -> {:ok, elements}
        other -> {:error, other}
      end
    end

    @doc "The participant of `participants/2` whose profile is `actor_url`, or nil (also on a failed read)."
    def participant(%__MODULE__{} = client, uuid, actor_url) do
      case participants(client, uuid) do
        {:ok, elements} -> Enum.find(elements, &(get_in(&1, ["actor", "url"]) == actor_url))
        _ -> nil
      end
    end

    @doc "What someone who is not logged in sees of the event's participants and counts: `{:ok, %{\"participants\", \"participantStats\"}}`."
    def public_participation(%__MODULE__{server: :mobilizon} = client, uuid) do
      query = """
      query($uuid: UUID!) { event(uuid: $uuid) { participants(page: 1, limit: 50) { total elements { actor { url } } } participantStats { going participant } } }
      """

      with {:ok, %{"event" => event}} <- graphql(%{client | auth: nil}, query, %{uuid: uuid}),
           do: {:ok, event}
    end

    @doc "Accepts (`:participant`) or refuses (`:rejected`) a participant of an event the account organises."
    def decide_participation(%__MODULE__{server: :mobilizon} = client, participant_id, role)
        when role in [:participant, :rejected],
        do:
          graphql(
            client,
            "mutation($id: ID!, $role: ParticipantRoleEnum!) { updateParticipation(id: $id, role: $role) { id role } }",
            %{id: participant_id, role: String.upcase(to_string(role))}
          )

    # ------------------------------------------------------------------
    # Friendica
    # ------------------------------------------------------------------

    @doc "Friendica's contact id for a handle or actor URL (it looks the account up, fetching it if needed)."
    def account_id(%__MODULE__{server: :friendica} = client, handle_or_url) do
      case get(client, "/api/v2/search", q: handle_or_url, resolve: true, type: "accounts") do
        {:ok, %{"accounts" => [%{"id" => id} | _]}} -> {:ok, id}
        other -> {:error, other}
      end
    end

    @doc "Follows an account (a contact id of `account_id/2`), so Friendica knows it as a contact."
    def follow_account(%__MODULE__{server: :friendica} = client, id),
      do: request(client, :post, "/api/v1/accounts/#{id}/follow", "", [])

    @doc """
    Makes Friendica fetch the post or event at `uri` (with its own signed request) and gives `{:ok, status}`, whose `id` is what `attend/3` and `activities/2` take; `{:error, :not_found}` when it cannot read it.
    """
    def resolve(%__MODULE__{server: :friendica} = client, uri) do
      case get(client, "/api/v2/search", q: uri, resolve: true, type: "statuses", limit: 5) do
        {:ok, %{"statuses" => statuses}} ->
          case Enum.find(statuses, &(&1["uri"] == uri or &1["url"] == uri)) do
            nil -> {:error, :not_found}
            status -> {:ok, status}
          end

        other ->
          {:error, other}
      end
    end

    @doc """
    Answers an event on Friendica (`/api/friendica/activity/attendyes`, `attendmaybe`, `attendno`): `:going`, `:interested` or `:not_going`, or `{:undo, answer}` to take that answer back. A new answer replaces the earlier one. `status_id` is `resolve/2`'s. Friendica has no way to ask to attend, and no organiser to approve it.
    """
    def attend(%__MODULE__{server: :friendica} = client, status_id, answer) do
      verb =
        case answer do
          {:undo, answer} -> "un" <> friendica_verb(answer)
          answer -> friendica_verb(answer)
        end

      post_form(client, "/api/friendica/activity/#{verb}.json", %{id: status_id})
    end

    defp friendica_verb(:going), do: "attendyes"
    defp friendica_verb(:interested), do: "attendmaybe"
    defp friendica_verb(:not_going), do: "attendno"

    @doc "Who answered, as the account sees it on Friendica: a map with `attendyes`, `attendmaybe` and `attendno`, each a list of accounts. `nil` on a failed read."
    def activities(%__MODULE__{server: :friendica} = client, status_id) do
      case get(client, "/api/statuses/show.json", id: status_id) do
        {:ok, %{"friendica_activities" => activities}} -> activities
        {:ok, [%{"friendica_activities" => activities}]} -> activities
        other -> warn(other, "no friendica_activities") && nil
      end
    end

    @doc "The event at `uri` in the account's Friendica calendar (`/api/friendica/events`), with its `name`, `desc`, `start_time` and `end_time`, or nil (also on a failed read). Friendica lists an event there once the account has its own copy of it, eg. after answering it or following its organiser, not after only looking it up with `resolve/2`. Reads the first 1000, oldest first."
    def calendar_event(%__MODULE__{server: :friendica} = client, uri) do
      case get(client, "/api/friendica/events.json", count: 1000) do
        {:ok, %{"events" => events}} -> Enum.find(events, &(&1["uri"] == uri))
        {:ok, events} when is_list(events) -> Enum.find(events, &(&1["uri"] == uri))
        other -> warn(other, "no calendar events") && nil
      end
    end

    @doc "Whether `activities/2` lists, under `key` (eg. `\"attendyes\"`), an account whose entry mentions `needle` (our username or host)."
    def listed?(activities, key, needle),
      do: Enum.any?(List.wrap(activities[key]), &(Jason.encode!(&1) =~ needle))

    # ------------------------------------------------------------------
    # our side
    # ------------------------------------------------------------------

    @doc """
    Creates an event here as the composer does for the preset (`"open"`, `"ask_to_attend"`, `"local_community"` or `"private"`), starting in a week, with a name, place, online link and image. `attrs` are merged into the event's attrs. Returns `{:ok, event}`.

    A `private` one is sent to nobody until someone is invited (`Bonfire.Gatherings.RSVPs.invite/4`).
    """
    def create_event(creator, preset_key, attrs \\ %{}) do
      preset = EventPresets.get(preset_key) || raise "no event preset #{inspect(preset_key)}"

      starts =
        DateTime.utc_now() |> DateTime.add(7 * 24 * 3600, :second) |> DateTime.truncate(:second)

      {:ok, image} =
        Bonfire.Files.upload(
          Bonfire.Files.ImageUploader,
          creator,
          Bonfire.Files.Simulation.image_file()
        )

      NativeEvents.create(
        current_user: creator,
        boundary: preset.visibility,
        membership: preset.membership,
        event_attrs:
          Map.merge(
            %{
              post_content: %{
                name: "Bonfire interop #{preset_key} #{System.unique_integer([:positive])}",
                html_body: "<p>A Bonfire interop test event, safe to ignore.</p>"
              },
              time_span: %{has_beginning: starts, has_end: DateTime.add(starts, 7200, :second)},
              place: "Grand Place, Brussels",
              extra_info: %{info: %{"online_address" => "https://example.com/bonfire-interop"}},
              uploaded_media: [image]
            },
            attrs
          )
      )
    end

    @doc "The fields of an event here, to compare with what a remote says of it."
    def fields(event) do
      event =
        repo().maybe_preload(event, [
          :post_content,
          :time_span,
          :extra_info,
          :media,
          primary_geolocation: :geolocation
        ])

      %{
        name: e(event, :post_content, :name, nil),
        starts: e(event, :time_span, :has_beginning, nil),
        ends: e(event, :time_span, :has_end, nil),
        place: e(event, :primary_geolocation, :geolocation, :name, nil),
        online_url: e(event, :extra_info, :info, "online_address", nil),
        images: length(List.wrap(e(event, :media, nil))),
        membership: Bonfire.Boundaries.Presets.membership_slug(event)
      }
    end

    @doc "Fetches the event at `ap_id` (a signed request from this instance) and waits up to `seconds` for it to become a native event here: `{:ok, event}` or `{:error, reason}`."
    def fetch_event(ap_id, seconds \\ 60) do
      with {:ok, %{data: data}} <- ActivityPub.Federator.Fetcher.fetch_object_from_id(ap_id),
           pointer_id when is_binary(pointer_id) <-
             Interop.await_pointer(data["id"] || ap_id, seconds: seconds) ||
               {:error, :never_became_local},
           %{} = event <- repo().get(Event, pointer_id) || {:error, :not_an_event} do
        {:ok, repo().maybe_preload(event, created: [creator: [character: :peered]])}
      end
    end

    @doc "The AP id of an event here or of a remote one, or nil when it has no AP object (eg. a private one nobody was invited to)."
    def ap_id(event) do
      case Object.get_cached(pointer: id(event)) do
        {:ok, %{data: %{"id" => ap_id}}} -> ap_id
        _ -> nil
      end
    end

    @doc "The organiser's AP id, as the event's document names it."
    def organiser_ap_id(event) do
      with {:ok, %{data: data}} <- Object.get_cached(pointer: id(event)) do
        data["attributedTo"] |> List.wrap() |> List.first() |> Object.get_ap_id()
      else
        _ -> nil
      end
    end

    @doc "Waits up to `seconds` for `person`'s answer to `event` here to be `answer` (nil: none). Returns whether it was."
    def await_answer(person, event, answer, seconds) do
      !!Interop.await(
        fn -> Bonfire.Gatherings.RSVPs.my_answer(person, event) == answer end,
        seconds: seconds,
        every: 3_000
      )
    end

    @doc """
    An unsigned GET of `url`, as an outsider with no account fetches it: `{status, body}`, or `{:error, reason}`. A signed outsider is a remote server that was not invited: use `interact/2` or `resolve/2` from its account.
    """
    def unsigned_fetch(url) do
      case HTTP.request(:get, url, "", [{"accept", @activity_json}]) do
        {:ok, %{status: status, body: body}} -> {status, body}
        error -> error
      end
    end

    @doc "Forwards every delivery of this instance (with the receiver's status) to `pid` as `{:delivered, document, context}`, while still feeding the observer already configured. Returns a function that puts the earlier observer back."
    def forward_deliveries(pid) do
      previous = Application.get_env(:activity_pub, :document_observer)

      Application.put_env(:activity_pub, :document_observer, fn document, context ->
        if context[:source] == :delivery, do: send(pid, {:delivered, document, context})
        if previous, do: ActivityPub.Observer.maybe_observe_with(previous, document, context)
        :ok
      end)

      fn ->
        case previous do
          nil -> Application.delete_env(:activity_pub, :document_observer)
          observer -> Application.put_env(:activity_pub, :document_observer, observer)
        end
      end
    end

    @doc "The deliveries `forward_deliveries/1` sent to this process, oldest first, as `%{document:, inbox:, status:}`, once none has arrived for `quiet` ms."
    def deliveries(quiet \\ 5_000, acc \\ []) do
      receive do
        {:delivered, document, context} ->
          deliveries(quiet, [
            %{document: document, inbox: context[:url], status: context[:status]} | acc
          ])
      after
        quiet -> Enum.reverse(acc)
      end
    end

    @doc "Prints what the person at the remote is to do, and how long the run waits for it."
    def ask_person(instruction, seconds) do
      IO.puts("""

      ── needs you, at the remote ────────────────────────────
      #{instruction}
      waiting #{seconds}s …
      ────────────────────────────────────────────────────────
      """)
    end

    # ------------------------------------------------------------------
    # requests
    # ------------------------------------------------------------------

    defp graphql(client, query, variables \\ %{}, image \\ nil) do
      {body, headers} =
        if image do
          multipart =
            Tesla.Multipart.new()
            |> Tesla.Multipart.add_field("query", query)
            |> Tesla.Multipart.add_field("variables", Jason.encode!(variables))
            |> add_image("banner", image)

          {multipart, []}
        else
          {Jason.encode!(%{query: query, variables: variables}),
           [{"content-type", "application/json"}]}
        end

      case request(client, :post, "/api", body, headers) do
        {:ok, %{"errors" => errors}} ->
          {:error, Enum.map(List.wrap(errors), &(&1["message"] || &1))}

        {:ok, %{"data" => data}} ->
          {:ok, data}

        other ->
          {:error, other}
      end
    end

    defp add_image(multipart, _name, nil), do: multipart

    defp add_image(multipart, name, %{path: path, filename: filename}) do
      Tesla.Multipart.add_file(multipart, path,
        name: name,
        filename: filename,
        headers: [{"content-type", MIME.from_path(path)}]
      )
    end

    defp get(client, path, params \\ []),
      do: request(client, :get, path, "", [], params: params)

    defp post_form(client, path, params),
      do:
        request(client, :post, path, URI.encode_query(params), [
          {"content-type", "application/x-www-form-urlencoded"}
        ])

    defp request(client, method, path, body, headers, opts \\ []) do
      headers = [{"accept", "application/json"} | headers] ++ List.wrap(client.auth)

      case HTTP.request(method, client.base <> path, body, headers, opts) do
        {:ok, %{status: status, body: response}} when status in 200..299 ->
          {:ok, decode(response)}

        {:ok, %{status: status, body: response}} ->
          {:error, {status, decode(response)}}

        {:error, reason} ->
          {:error, reason}
      end
    end

    defp decode(body) do
      case Jason.decode(body) do
        {:ok, decoded} -> decoded
        _ -> body
      end
    end
  end
end
