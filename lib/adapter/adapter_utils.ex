# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Federate.ActivityPub.AdapterUtils do
  use Bonfire.Common.Utils
  # alias Bonfire.Common.URIs
  import Bonfire.Federate.ActivityPub
  import ActivityPub.Config, only: [is_in: 2]
  alias Needle.Pointer
  alias ActivityPub.Actor
  alias ActivityPub.Object
  alias Bonfire.Data.ActivityPub.Peered
  alias Bonfire.Me.Users
  alias Bonfire.Me.Characters
  # alias Bonfire.Social.Threads
  alias Ecto.Association.NotLoaded
  alias Bonfire.Federate.ActivityPub.Adapter
  alias Bonfire.Federate.ActivityPub.Incoming
  import Untangle

  # TODO: refactor, clean up, and split into more logical modules

  @default_service_character_id "1NSTANCEB0TACT0RSACTS4M0DS"
  @default_service_character_username "Instance Bot"

  @doc """
  The id of the instance bot, which signs our fetches: `config :bonfire_federate_activitypub, :service_character_id`, else `#{@default_service_character_id}`.

  An admin replaces the bot by setting a new id (a UID) and handle (`service_character_username/0`), eg. when servers that keep the first key they fetched for an actor (GoToSocial) hold an old key of it: a new bot is an actor they have never seen, so they fetch its key. The bot is made on first use. Earlier bots stay accounts of ours, recognised through `service_character_ids/0`. An id that is not a UID is ignored, with an error logged.
  """
  def service_character_id do
    case Config.get([:bonfire_federate_activitypub, :service_character_id], nil) do
      nil ->
        @default_service_character_id

      id ->
        if Needle.UID.valid?(id),
          do: id,
          else:
            error(
              id,
              "The configured service_character_id is not a UID, using the default bot"
            ) && @default_service_character_id
    end
  end

  @doc "The handle of the instance bot: `config :bonfire_federate_activitypub, :service_character_username`, else `#{@default_service_character_username}`. Used when the bot is made, so changing it alone renames nothing: set a new `service_character_id/0` with it."
  def service_character_username,
    do:
      Config.get(
        [:bonfire_federate_activitypub, :service_character_username],
        @default_service_character_username
      )

  @doc "The ids of every bot of ours, the current one and earlier ones, as listed in `config :bonfire_federate_activitypub, :service_character_ids` (an admin who replaces the bot adds the new id there). For the places that must recognise any bot, eg. to keep it out of user lists, or to give it a username-based actor URL (`Bonfire.Common.URIs`), where `service_character_id/0` is only the current one."
  def service_character_ids,
    do: Config.get([:bonfire_federate_activitypub, :service_character_ids], [])

  @types_characters Application.compile_env(
                      :bonfire,
                      :types_character_schemas,
                      [
                        Bonfire.Data.Identity.User,
                        # CommonsPub.Communities.Community,
                        # CommonsPub.Collections.Collection,
                        Bonfire.Data.Identity.Character,
                        Bonfire.Classify.Category
                      ]
                    )

  def public_uri(), do: ActivityPub.Config.public_uri()
  def public_uris(), do: ActivityPub.Config.public_uris()

  def log(l) do
    # if Bonfire.Common.Config.get(:log_federation), do:
    # Logger.info(inspect(l))
    Untangle.log_or_flood(:info, l)
  end

  def ap_base_url() do
    Adapter.base_url() <>
      System.get_env("AP_BASE_PATH", "/pub")
  end

  @doc "The id of the collection an activity targets, whether it arrived as a bare URL or was already fetched into an object by `Incoming.receive_activity/1`."
  def collection_target_id(%{"target" => target}), do: collection_target_id(target)
  def collection_target_id(target) when is_binary(target), do: target
  def collection_target_id(%{} = target), do: e(target, "id", nil) || e(target, :data, "id", nil)
  def collection_target_id(_), do: nil

  @doc """
  Our mirror of a remote group, given its ap_id, or nil. Only one we already hold, since this is called with ids that arrive in deliveries, and looking one up must never make us fetch an actor someone named.

  For the group that RELAYED an activity (FEP-1b12): its `Announce` shows it accepted the post, which is what makes the post published in our mirror of it, where merely being named in `audience` proves nothing (see `local_group_audiences/2`).
  """
  #
  # `create: true` is for the group that RELAYED an activity: it is the deliverer rather than an id someone named, so resolving it (and making its mirror) is what handling its `Announce` does anyway. Without this the first post a community relays to us would miss it, since the mirror is otherwise only made a moment later, when its `Announce` is handled as a boost
  def mirrored_group(ap_id, opts \\ [])

  def mirrored_group(ap_id, opts) when is_binary(ap_id) do
    case get_character_by_ap_id(ap_id) do
      # by `__struct__` rather than `%Category{}`, since classify compiles after this extension
      {:ok, %{__struct__: Bonfire.Classify.Category} = group} ->
        group

      _ ->
        # `get_cached_or_fetch` because this is the RELAYER, the same actor the `Announce`'s boost clause resolves right after: on a real delivery it is already cached from checking the signature, and when the activity was handed over otherwise (e.g. fetched, or a test) it is fetched here rather than a moment later
        with true <- opts[:create] == true,
             {:ok, %{data: %{"type" => "Group"}}} <-
               ActivityPub.Actor.get_cached_or_fetch(ap_id: ap_id),
             {:ok, %{__struct__: Bonfire.Classify.Category} = group} <-
               Bonfire.Federate.ActivityPub.Adapter.maybe_create_remote_actor(ap_id) do
          group
        else
          _ -> nil
        end
    end
  end

  def mirrored_group(_, _), do: nil

  @doc """
  The ids of the local users whose followers get a reply to the post `post_id` forwarded to them: the creators of the post and of its ancestors, and whoever boosted or quoted the post. Each once, in no particular order.

  One query, of each context's own: the thread's (`Threads.query_creator_ids_in_reply_path/1`), the boosts' and the quotes', with who is local as a join (no `Peered` row).
  """
  def local_actor_ids_to_forward_to(post_id) do
    import Ecto.Query

    candidates =
      Bonfire.Social.Threads.query_creator_ids_in_reply_path(post_id)
      # `union` (not `union_all`) leaves each id once
      |> union(^Bonfire.Social.Boosts.query_booster_ids(post_id))
      |> union(^Bonfire.Social.Quotes.query_quoter_ids(post_id))

    from(candidate in subquery(candidates),
      left_join: peered in Peered,
      on: peered.id == candidate.creator_id,
      where: is_nil(peered.id) and not is_nil(candidate.creator_id),
      select: candidate.creator_id
    )
    |> repo().all()
  end

  @doc """
  The LOCAL groups or topics an incoming object says it belongs to, in the order it named them.

  Only for ones we HOST, where this is the whole signal. For a group we FOLLOW, belonging comes from that group's own `Announce`, and it must keep coming from there: a remote naming someone else's group proves nothing. Here the group is ours, so the claim is addressed to the one authority that can settle it, and settling it is what our `Announce` then publishes.

  `audience` is read first because FEP-1b12 marks belonging with it, then `to` and `cc`, which is where Lemmy reads addressing and where our own outgoing posts also name the group. Both the object and the activity are searched, since Friendica puts `audience` only on the `Create` while Lemmy puts it on both.

  Returns a LIST because `audience` may name several: a post can belong to more than one taxonomy, each announcing it to its own followers.

  A REPLY that names nothing falls back to the group of the thread it is answering. That is the only route a microblog reply has, since Mastodon, Akkoma, GoToSocial and the Misskey family send `Create{Note}` with no `audience` at all, and it is the same rule our own replies follow outgoing. Only consulted when the addressing named nothing, so the threadiverse case (where the group IS named) costs no extra lookup.
  """
  def local_group_audiences(activity_data, object_data \\ %{}) do
    case addressed_local_categories(activity_data, object_data) do
      [] -> List.wrap(group_of_thread(object_data["inReplyTo"]))
      categories -> categories
    end
  end

  defp addressed_local_categories(activity_data, object_data) do
    ([object_data["audience"], activity_data["audience"]] ++
       List.wrap(object_data["to"]) ++
       List.wrap(object_data["cc"]) ++
       List.wrap(activity_data["to"]) ++ List.wrap(activity_data["cc"]))
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(&1 in ActivityPub.Config.public_uris()))
    |> Enum.uniq()
    # a string comparison, so the ordinary case (a remote author, their followers collection, Public) reaches no query at all
    |> Enum.filter(&String.starts_with?(&1, Bonfire.Common.URIs.base_url()))
    |> Enum.map(&actor_id_segment/1)
    |> Enum.reject(&is_nil/1)
    |> ordered_local_categories()
  end

  defp group_of_thread(in_reply_to) when is_binary(in_reply_to) do
    # a parent of ours is found by its AP row (it has no `Peered` URI), a remote parent whose AP row was pruned through its `Peered` URI
    with pointer_id when is_binary(pointer_id) <- get_pointer_id_by_ap_id(in_reply_to),
         {:ok, _object, %{} = group} <-
           maybe_apply(Bonfire.Classify.Categories, :group_of_object, [pointer_id],
             fallback_return: nil
           ) do
      debug(group, "the reply inherits the group of the thread it is in")
      group
    else
      _ -> nil
    end
  end

  defp group_of_thread(_), do: nil

  # Fetched as a SET rather than one candidate at a time: a post mentioning several local people would otherwise cost a query each to discover that none of them is a category. Two queries at worst, one in practice, none when nothing local is addressed.
  #
  # ALL of them, not the first: `audience` may be a list, which is the ForumWG's answer for a post belonging to several taxonomies, each announcing to its own followers. Order is still kept, `audience` before `to`/`cc`, because the first is taken as the tree parent downstream.
  defp ordered_local_categories([]), do: []

  defp ordered_local_categories(segments) do
    categories = local_categories(segments)

    segments
    |> Enum.flat_map(fn segment ->
      Enum.filter(
        categories,
        &(Enums.id(&1) == segment or e(&1, :character, :username, nil) == segment)
      )
    end)
    |> Enum.uniq_by(&Enums.id/1)
  end

  defp local_categories(segments) do
    {ids, usernames} = Enum.split_with(segments, &Types.is_uid?/1)

    categories_by(:id, ids) ++ categories_by(:username, usernames)
  end

  defp categories_by(_filter, []), do: []

  defp categories_by(filter, values) do
    maybe_apply(
      Bonfire.Classify.Categories,
      :list,
      [[{filter, values}], [skip_boundary_check: true, preload: :character]],
      fallback_return: nil
    )
    |> e(:edges, [])
  end

  # both forms are live: a ULID id (`/pub/group/01J3…`) for actors created since the instance's cutoff, and the older `/pub/actors/<username>`, which is also what tests get unless the cutoff is primed
  defp actor_id_segment(ap_id) do
    case URI.parse(ap_id).path |> to_string() |> String.split("/", trim: true) do
      [_ | _] = segments -> List.last(segments)
      _ -> nil
    end
  end

  @doc """
  Actors an activity names that might own a collection it targets: its `actor`, plus everyone it addresses.

  The owner of a collection is whoever DECLARES it, which need not be the activity's actor: a moderator adding another moderator acts on the COMMUNITY's collection, and names the community in `cc`. So these are candidates only, never an answer: what identifies an owner is that actor's own data pointing at the target, which a caller has to check.
  """
  def collection_owner_candidates(data) do
    ([e(data, "actor", "id", nil) || e(data, "actor", nil)] ++
       List.wrap(data["cc"]) ++ List.wrap(data["to"]) ++ List.wrap(data["audience"]))
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(&1 in ActivityPub.Config.public_uris()))
    |> Enum.uniq()
  end

  def is_public?(%{public: first} = _object, %{public: second} = _activity) do
    case {first, second} do
      {true, true} -> true
      {nil, true} -> true
      {true, nil} -> true
      _ -> false
    end

    # |> debug()
  end

  def is_public?(%{public: public?} = _object, _) do
    public? || false
  end

  def is_public?(_, %{public: public?} = _object) do
    public? || false
  end

  def is_public?(%{public: public?}) do
    public? || false
  end

  def is_local?(thing, opts \\ [])

  def is_local?(thing, preload_if_needed) when is_boolean(preload_if_needed),
    do: is_local?(thing, preload_if_needed: preload_if_needed)

  def is_local?(thing, opts) do
    # every bot of ours, the current one and earlier ones, as a map so the clauses below can match an id against it in a guard
    bots = Map.new([service_character_id() | service_character_ids()], &{&1, true})

    if is_binary(thing) do
      if opts[:preload_if_needed] != false do
        Bonfire.Common.Needles.one(thing, skip_boundary_check: true)
      else
        thing
      end
    else
      thing
    end
    # |> debug("thing")
    |> case do
      true ->
        true

      false ->
        false

      {:ok, thing} ->
        is_local?(thing, opts)

      %{id: id} when is_map_key(bots, id) ->
        if opts[:exclude_service_character], do: true, else: false

      %{is_local: true} ->
        true

      %Bonfire.Data.ActivityPub.Peered{} ->
        false

      # a Peer is a known remote instance (the local instance is never stored as a Peer) — e.g. a
      # single-user instance whose actor URI is the instance root
      %Bonfire.Data.ActivityPub.Peer{} ->
        false

      %{character: %{peered: %Peered{}}} ->
        false

      %{peered: %Peered{}} ->
        false

      %{creator_id: id} when is_map_key(bots, id) ->
        if opts[:exclude_service_character], do: true, else: false

      %{creator: %{id: id}} when is_map_key(bots, id) ->
        if opts[:exclude_service_character], do: true, else: false

      %{creator: %{peered: %Peered{}}} ->
        false

      %{created: %{peered: %Peered{}}} ->
        false

      %{created: %{creator_id: id}} when is_map_key(bots, id) ->
        if opts[:exclude_service_character], do: true, else: false

      %{created: %{creator: %{id: id}}} when is_map_key(bots, id) ->
        if opts[:exclude_service_character], do: true, else: false

      %{created: %{creator: %{peered: %Peered{}}}} ->
        false

      # a marked creator carries locality on `character.peered` (top-level `peered` may be NotLoaded)
      %{created: %{creator: %{character: %{peered: %Peered{}}}}} ->
        false

      %{creator: %{character: %{peered: %Peered{}}}} ->
        false

      %{character: %{peered: nil}} ->
        true

      %{peered: nil} ->
        true

      %{creator: %{peered: nil}} ->
        true

      %{created: %{creator: %{peered: nil}}} ->
        true

      # a marked creator carries locality on `character.peered` (top-level `peered` may be NotLoaded)
      %{created: %{creator: %{character: %{peered: nil}}}} ->
        true

      %{creator: %{character: %{peered: nil}}} ->
        true

      %{created: %{peered: nil}} ->
        true

      %{user: %{peered: nil}} ->
        true

      # an actor whose `:peered` isn't loaded yet (directly, or via character/creator/created/user) —
      # preload it when allowed, otherwise flag the un-preloaded subject. These `NotLoaded` shapes
      # are the only ones we raise on; a non-actor object (e.g. a Circle) carries no such field and
      # falls through to the `_` clause below as local.
      %{character: %{peered: %NotLoaded{}}} = object ->
        maybe_preload_peered(object, opts)

      %{peered: %NotLoaded{}} = object ->
        maybe_preload_peered(object, opts)

      %{creator: %{peered: %NotLoaded{}}} = object ->
        maybe_preload_peered(object, opts)

      %{created: %{creator: %{peered: %NotLoaded{}}}} = object ->
        maybe_preload_peered(object, opts)

      %{created: %{creator: %{character: %{peered: %NotLoaded{}}}}} = object ->
        maybe_preload_peered(object, opts)

      %{creator: %{character: %{peered: %NotLoaded{}}}} = object ->
        maybe_preload_peered(object, opts)

      %{created: %{peered: %NotLoaded{}}} = object ->
        maybe_preload_peered(object, opts)

      %{user: %{peered: %NotLoaded{}}} = object ->
        maybe_preload_peered(object, opts)

      _ ->
        warn(
          thing,
          "is_local?: object could not be classified, please make sure it is a local/remote object, and preload it at the source, or pass a loaded struct (not a bare id/map). See queries_subject_circles_test.exs"
        )

        true
    end
  end

  # an actor reached without its `:peered` loaded: preload it (avoiding the per-build N+1 by doing
  # it once at the source is still preferable), or — when we mustn't fetch (`preload_if_needed:
  # false`, the boundary path) — flag the misuse via `Untangle.err` (raising in `:test` so the
  # offending caller is found, non-fatal in dev/prod) and return the caller's `on_unclassifiable`
  # sentinel (so the boundary path can add no locality circle), defaulting to local.
  defp maybe_preload_peered(object, opts) do
    preload_if_needed? = opts[:preload_if_needed]

    if preload_if_needed? != false do
      if is_nil(preload_if_needed?),
        do:
          err(
            object,
            "is_local?: object reached locality classification without loaded `:peered` info, Peered is now being preloaded, but please preload it at the source instead, and pass a loaded struct (not a bare id/map). See queries_subject_circles_test.exs"
          )

      preload_peered(object)
      |> info("preloaded peered info")
      |> is_local?(Keyword.put(opts, :preload_if_needed, false))
    else
      err(
        object,
        "is_local?: object reached locality classification without loaded `:peered` info, please preload it at the source, and pass a loaded struct (not a bare id/map). See queries_subject_circles_test.exs"
      )

      Keyword.get(opts, :on_unclassifiable, nil)
    end
  end

  @doc """
  Returns `true` only when the subject is definitely local.
  Unlike `is_local?/2`, this never defaults to `true` for unknown subjects — safe for
  allowlist checks where a false positive would bypass federation restrictions.
  """
  def local_subject?(%ActivityPub.Actor{local: local}), do: local == true

  # a remote/unresolved actor often arrives as a %URI{} — route it through the string check
  # so its host is compared to the local base (otherwise it would hit the `-> true` catch-all)
  def local_subject?(%URI{} = uri), do: local_subject?(URI.to_string(uri))

  def local_subject?(subject) when is_binary(subject) do
    if String.contains?(subject, "://") do
      base = ap_base_url()
      String.starts_with?(subject, base) or String.starts_with?(subject, Adapter.base_url())
    else
      # bare identifier (username, ULID, etc.) — not a remote URI, assume local
      true
    end
  end

  # a subject can arrive as a list of actors (e.g. from `all_actors/1`) — local only if non-empty
  # and every member is local, so a remote actor in the list isn't treated as local
  def local_subject?(list) when is_list(list),
    do: list != [] and Enum.all?(list, &local_subject?/1)

  def local_subject?(_), do: true

  def preload_peered(object) do
    case object do
      %{peered: _, created: _} ->
        object
        |> repo().maybe_preload([:peered, created: [creator: :peered]])

      %{peered: _} ->
        object
        |> repo().maybe_preload(:peered)

      %{character: _} ->
        object
        |> repo().maybe_preload(character: :peered)

      %{creator: _} ->
        object
        |> repo().maybe_preload(creator: :peered)

      %{created: _} ->
        object
        |> repo().maybe_preload(created: [:peered, creator: :peered])

      %{user: _} ->
        object
        |> repo().maybe_preload(user: :peered)

      _ ->
        warn(object, "did not know how to preload peered")
        object
    end
  end

  def get_actor_username(%{preferred_username: u}) when is_binary(u), do: u
  def get_actor_username(%{username: u}) when is_binary(u), do: u

  def get_actor_username(%{character: %NotLoaded{}} = obj),
    do: get_actor_username(repo().maybe_preload(obj, character: [:peered]))

  def get_actor_username(%{character: c}), do: get_actor_username(c)
  def get_actor_username(u) when is_binary(u), do: u
  def get_actor_username(_), do: nil

  # the data an AP actor needs, preloaded on any character-bearing struct (User, Category,
  # Pointer, ...) — a superset list: `prune: true` fits it to what each schema actually has
  defp preload_character_data(character) do
    repo().maybe_preload(
      character,
      [
        :actor,
        :settings,
        :profile,
        :shared_user,
        character: [:peered]
      ],
      prune: true
    )
  end

  def get_character(q, opts \\ [])

  def get_character("http" <> _ = q, opts) do
    skip?(:ap_id, opts) || get_character_by_ap_id(q)
  end

  def get_character(q, opts) when is_binary(q) do
    skip?(:username, opts) || get_character_by_username(q, opts)
  end

  def get_character(%struct{id: _} = character, _opts) when struct not in [Actor, Pointer] do
    {:ok, preload_character_data(character)}
  end

  def get_character(%{pointer: %{id: _} = pointer}, _opts) do
    {:ok, preload_character_data(pointer)}
  end

  def get_character(%{pointer_id: pointer_id}, opts) when is_binary(pointer_id) do
    skip?(:id, opts) || get_character_by_id(pointer_id, opts)
  end

  def get_character(%struct{id: pointer_id} = object, opts)
      when is_binary(pointer_id) and struct not in [Actor, Object] do
    if not skipped?(:id, opts) do
      get_character_by_id(pointer_id, opts)
    else
      case object do
        %Pointer{} ->
          {:ok, preload_character_data(object)}

        _ when is_struct(object) ->
          {:ok, object}

        %{__typename: Pointer} ->
          {:ok, object}

        other ->
          error(other, "unrecognised")
          {:error, :not_found}
      end
    end
  end

  def get_character(%{ap_id: q}, opts) when is_binary(q) do
    skip?(:ap_id, opts) || get_character_by_ap_id(q)
  end

  def get_character(%{username: q}, opts) when is_binary(q) do
    skip?(:username, opts) || get_character_by_username(q, opts)
  end

  def get_character(q, _opts) do
    warn(q, "dunno how")
    {:error, :not_found}
  end

  defp skip?(type, opts) do
    if skipped?(type, opts), do: {:error, :not_found}
  end

  # every lookup that hands on to another appends its own `skip:` (`opts ++ [skip: :id]`), so there can be several, and `opts[:skip]` reads only the first: a character whose lookups each return a bare pointer (an archived group, which `Needles.get/2` can't follow) then went from username to id and back to id forever
  defp skipped?(type, opts), do: type in Keyword.get_values(opts, :skip)

  def get_character_by_username(username, opts \\ [])

  def get_character_by_username({:ok, c}, opts), do: get_character_by_username(c, opts)

  def get_character_by_username("@" <> username, opts),
    do: get_character_by_username(username, opts)

  def get_character_by_username(username, opts) when is_binary(username) do
    opts = opts_for_ap_boundarisation(opts)

    with {:error, :not_found} <- Users.by_username(username, opts) do
      debug(username, "not a user, check for any other character types")
      Bonfire.Common.Needles.get(username, opts)
    end
    ~> get_character(opts ++ [skip: :username])
  end

  def get_character_by_username(other, opts) do
    error(other, "Dunno how to look for character, attempt fallback to `get_character/1`")
    get_character(other, opts ++ [skip: :username])
  end

  # boundarise AP-context lookups as the `activity_pub` circle (unless the caller sets a subject), NOT as guest: nonfederated groups/topics deliberately let web guests see/read while denying the activity_pub circle, so their actors must not resolve in AP contexts
  defp opts_for_ap_boundarisation(opts) do
    # NOT put_new: an explicitly-set `current_user: nil` (common caller pattern) must also fall back to the circle, not to guest
    case Keyword.get(opts, :current_user) do
      nil -> Keyword.put(opts, :current_user, Bonfire.Boundaries.Circles.get_id(:activity_pub))
      _ -> opts
    end
  end

  @doc """
  Whether the character's own boundaries permit federating it as an actor.

  Eg. groups/topics preset visibility grants or explicitly denies the `activity_pub` circle, which is the source of truth for whether a group federates (see `Bonfire.Classify.Boundaries.sync_activity_pub_visibility/3`). The subject checked must be the `activity_pub` circle, NOT guest, so nonfederated group visibilities deliberately let web guests see/read while denying federation. 
  """
  # opts are threaded into the boundary check so a caller that has already established authorisation can say so: during a DELETE the character's grants have deliberately been torn down first (they must really be gone before we tell other instances they are), and without the caller's opts this check would then deny federating their own `Delete`
  def character_ap_readable?(character, opts \\ []) do
    if is_local?(character) do
      Bonfire.Boundaries.can?(:activity_pub, :read, character, opts) == true
    else
      true
    end
  end

  @doc """
  Whether another server can reach this object, which is what makes interacting with it from there possible at all: false for a local character whose boundaries deny the `activity_pub` circle (eg. a non-federated group), true for anything remote.

  Takes an id as well as a struct, loading it with its locality. Meant for the cold path of a logged-out visitor's Join or Follow, whose buttons hold only an id, so the load happens there rather than on every page.
  """
  def remotely_reachable?(id) when is_binary(id) do
    case Bonfire.Common.Needles.get(id, skip_boundary_check: true) do
      {:ok, object} -> remotely_reachable?(object)
      _ -> false
    end
  end

  def remotely_reachable?(%{} = object),
    do: object |> preload_peered() |> character_ap_readable?()

  def remotely_reachable?(_), do: false

  def get_character_by_id(id, opts \\ [skip_boundary_check: true])

  def get_character_by_id(id, opts)
      when is_binary(id) do
    opts = opts_for_ap_boundarisation(opts)

    if pointer_id = uid(id) do
      Bonfire.Common.Needles.get(pointer_id, opts)
      ~> get_character(opts ++ [skip: :id])
    else
      error(id, "Expected a UID, attempt fallback to `get_character/1`")
      get_character(id, opts ++ [skip: :id])
    end
  end

  def get_character_by_id(other, opts) do
    error(other, "Dunno how to look for character, attempt fallback to `get_character/1`")
    get_character(other, opts ++ [skip: :id])
  end

  def get_character_by_ap_id(ap_id, opts \\ [])

  def get_character_by_ap_id(ap_id, opts) when is_binary(ap_id) do
    local_instance = ap_base_url()
    opts = opts_for_ap_boundarisation(opts) |> Keyword.put_new(:skip_boundary_check, true)

    case get_actor_by_ap_id(ap_id, local_instance) do
      {:error, :not_found} ->
        debug(ap_id, "could not find AP Actor, check if we have a Peered linking to a character")

        get_pointable_by_peered_ap_id(ap_id, opts)

      actor ->
        actor
        # skip remains the default, but a caller opting into checks via `skip_boundary_check: false` gets the AP-circle subject rather than guest
        |> return_pointable(opts)
    end
  end

  def get_character_by_ap_id(%{ap_id: ap_id}, opts) when is_binary(ap_id) do
    get_character_by_ap_id(ap_id, opts)
  end

  def get_character_by_ap_id(%{"id" => ap_id}, opts) when is_binary(ap_id) do
    get_character_by_ap_id(ap_id, opts)
  end

  def get_character_by_ap_id(%{data: %{"id" => ap_id} = _data}, opts) do
    get_character_by_ap_id(ap_id, opts)
  end

  def get_character_by_ap_id(%{username: username} = actor, opts) when is_binary(username) do
    get_character_by_username(ActivityPub.Actor.format_username(actor), opts)
  end

  # def get_character_by_ap_id(%{username: username}) when is_binary(username) do
  #   get_character_by_username(username)
  # end
  # def get_character_by_ap_id(%{"preferredUsername" => username}) when is_binary(username) do
  #   get_character_by_username(username) |> info("preferredUsername: #{username}")
  # end

  def get_character_by_ap_id(other, opts) do
    error(
      other,
      "Invalid parameters when looking up an actor, attempt fallback to `get_character/1`"
    )

    get_character(other, opts ++ [skip: :ap_id])
  end

  @doc "without :ok / :error tuple"
  def get_character_by_ap_id!(ap_id, opts \\ []) do
    case get_character_by_ap_id(ap_id, opts) do
      {:ok, character} -> character
      # TEMP
      %{} = character -> character
      _ -> nil
    end
  end

  def get_local_character_by_ap_id(ap_id, local_instance \\ nil, opts \\ [])
      when is_binary(ap_id) do
    # FIXME: this is fragile as doesn't support hostname/port changes
    local_instance = local_instance || ap_base_url()
    opts = opts_for_ap_boundarisation(opts)

    # NEW actors use a ULID-based URL (/pub/person|group|application/<ULID>), resolve by pointer id. Existing actors keep /pub/actors/<username>, handled by the trim below.
    # NOTE: resolving by AP URL is inherently an AP context, so (unlike bare `get_character_by_id`) this defaults to boundarised-as-activity_pub-circle rather than skip_boundary_check
    if actor_id = actor_pointer_id_from_url(ap_id, local_instance) do
      get_character_by_id(actor_id, opts)
      |> Characters.mark_as(:local)
    else
      username =
        String.trim_leading(ap_id, "#{local_instance}/actors/")
        |> debug("username?")

      if username != ap_id and !is_local_collection_or_built_in?(ap_id),
        do:
          get_character_by_username(username, opts)
          |> Characters.mark_as(:local)
    end
  end

  def get_pointable_by_peered_ap_id(ap_id, opts \\ []) do
    Bonfire.Federate.ActivityPub.Peered.get(ap_id)
    # skip remains the default (first occurrence wins, so caller opts take precedence), but a caller opting into checks via `skip_boundary_check: false` gets the AP-circle subject rather than guest
    |> return_pointable(
      opts_for_ap_boundarisation(opts)
      |> Keyword.put_new(:skip_boundary_check, true)
    )
  end

  def is_local_collection_or_built_in?("https://www.w3.org/ns/activitystreams#Public"),
    do: true

  def is_local_collection_or_built_in?(ap_id) when is_binary(ap_id),
    do: is_local_collection?(ap_id) || ActivityPub.Utils.has_as_public?(ap_id)

  def is_local_collection_or_built_in?(ap_id),
    do: ActivityPub.Utils.has_as_public?(ap_id)

  def is_local_collection?(ap_id) when is_binary(ap_id),
    do: String.ends_with?(ap_id, ["/followers", "/following", "/outbox", "/inbox"])

  def the_ap_id(%{ap_id: ap_id}) when is_binary(ap_id) do
    ap_id
  end

  def the_ap_id(%{"id" => ap_id}) when is_binary(ap_id) when is_binary(ap_id) do
    ap_id
  end

  def the_ap_id(%{data: %{"id" => ap_id} = _data}) do
    ap_id
  end

  def the_ap_id(ap_id) when is_binary(ap_id) do
    ap_id
  end

  def all_actors(activity) do
    actors =
      ([ed(activity, "actor", nil)] ++
         [ed(activity, "object", "actor", nil)] ++
         [ed(activity, "object", "attributedTo", nil)] ++
         [ed(activity, "attributedTo", nil)])
      |> List.flatten()
      |> filter_empty(nil)
      |> debug("found actors")

    # for actors themselves
    (actors || [activity])
    # |> debug
    # |> Enum.map(&id_or_object_id/1)
    # |> debug
    |> filter_empty([])
    # |> debug
    # |> Enum.uniq()
    |> Enum.uniq_by(&id_or_object_id/1)
    |> debug("final actors")
  end

  def all_known_recipient_characters(activity_data, object_data \\ nil) do
    all_activity_recipients(activity_data, object_data)
    |> Enum.reject(&(&1 in public_uris()))
    |> debug("recipients ap_ids to include")
    |> Enum.map(fn ap_id ->
      with {:ok, user} <- Bonfire.Me.Users.by_ap_id(ap_id) do
        {ap_id, user |> repo().maybe_preload(:settings)}
      else
        _ ->
          # Try fetching unknown remote actors
          with {:ok, actor} <- ActivityPub.Actor.get_cached_or_fetch(ap_id: ap_id),
               {:ok, user} <- e(actor, :pointer, nil) || Bonfire.Me.Users.by_ap_id(ap_id) do
            {ap_id, user |> repo().maybe_preload(:settings)}
          else
            _ ->
              debug(ap_id, "Could not find or fetch recipient")
              nil
          end
      end
    end)
    |> Enum.uniq_by(fn
      {ap_id, _user} -> ap_id
      nil -> nil
      other -> other
    end)
    |> filter_empty([])
    |> debug()
  end

  def all_activity_recipients(
        activity_data,
        object_data \\ nil,
        _fields \\ [:to, :bto, :cc, :bcc, :audience]
      ) do
    (all_object_recipients(activity_data) ++
       if(object_data, do: all_object_recipients(object_data), else: []))
    |> debug("all_recipients ap_ids")
  end

  def all_object_recipients(activity_or_object, fields \\ [:to, :bto, :cc, :bcc, :audience]) do
    [e(activity_or_object, :data, nil), activity_or_object]
    |> Enum.reject(&is_nil/1)
    |> Enum.flat_map(&all_fields(&1, fields))
    # Also include actors implied by `object`/`target` for types where the relevant
    # party is not addressed in to/cc (Follow, Like, Announce, Undo, Accept, Add, etc.)
    |> Kernel.++(object_implied_actor_ids(activity_or_object))
    |> debug("all_recipients")
    |> List.flatten()
    |> cleanup_list()
    |> debug("cleaned_recipients")
  end

  defp all_fields(activity, fields) do
    fields
    |> Enum.map(&id_or_object_id(ed(activity, &1, nil) |> debug("ed for #{&1}")))

    # |> debug
  end

  defp cleanup_list(list) do
    list
    |> filter_empty([])
    |> Enum.uniq()
  end

  def ids_or_object_ids(list) do
    (list || [])
    |> Enum.map(&id_or_object_id(&1))
    |> cleanup_list()
  end

  @doc """
  The AP id other servers know `object` (a pointable, or its id) by, for referring to it in an outgoing activity: the id of its stored AP object (what its `Create` carried, or the id of the remote object it came from), else its canonical URL.

  Use it rather than `Bonfire.Common.URIs.canonical_url/1` there: that one prefers a saved original URL (eg. an imported post's address on the site it came from), which other servers never saw as the object's id. Costs one cached AP object lookup.
  """
  def federated_object_id(object) do
    case Object.get_cached(pointer: object) do
      {:ok, %{data: %{"id" => id}}} when is_binary(id) -> id
      _ -> URIs.canonical_url(object)
    end
  end

  def id_or_object_id(nil) do
    nil
  end

  def id_or_object_id(%{ap_id: id}) when is_binary(id) do
    id
  end

  def id_or_object_id(%{"id" => id}) when is_binary(id) do
    id
  end

  def id_or_object_id(%{data: %{"id" => id}}) when is_binary(id) do
    id
  end

  def id_or_object_id(%{object: %{"id" => id}}) when is_binary(id) do
    id
  end

  def id_or_object_id(id) when is_binary(id) do
    id
  end

  def id_or_object_id(%{character: %{peered: %{canonical_uri: id}}}) when is_binary(id) do
    id
  end

  def id_or_object_id(%{peered: %{canonical_uri: id}}) when is_binary(id) do
    id
  end

  def id_or_object_id(%{canonical_uri: id}) when is_binary(id) do
    id
  end

  def id_or_object_id(%{character: %{peered: nil}} = object) do
    debug(object, "local actor, so could not find AP ID - generate it instead")
    URIs.canonical_url(object)
  end

  def id_or_object_id(%{peered: nil} = object) do
    debug(object, "local actor, so could not find AP ID - generate it instead")
    URIs.canonical_url(object)
  end

  def id_or_object_id(%{actor: %{id: _}} = object) do
    debug(object, "local actor, so could not find AP ID - attempt to generate it instead")
    URIs.canonical_url(object)
  end

  def id_or_object_id(%{character: %{peered: %Ecto.Association.NotLoaded{}}} = object) do
    error(object, "peered not preloaded, so could not find AP ID")
    nil
  end

  def id_or_object_id(%{peered: %Ecto.Association.NotLoaded{}} = object) do
    error(object, "peered not preloaded, so could not find AP ID")
    nil
  end

  def id_or_object_id(objects) when is_list(objects) do
    ids_or_object_ids(objects)
  end

  def id_or_object_id(other) do
    error(other, "could not find AP ID")
    nil
  end

  def is_follow?(%{"type" => "Follow"}), do: true
  def is_follow?(%{type: "Follow"}), do: true
  def is_follow?(_), do: false

  @doc """
  Returns AP IDs of actors/objects implied by the `object` (and `target`) field of an
  activity, for activity types where the relevant party is NOT addressed via `to`/`cc`/`bcc`.

  These are the entities whose per-actor blocks/allowlists should be consulted, even though
  they don't appear in the addressing fields.

  | Type | Relevant party | Source field |
  |------|---------------|-------------|
  | Follow | the followed actor | `object` |
  | Block | the blocked actor | `object` |
  | Like/Dislike/EmojiReact/Announce | author of the liked/boosted content | `object.attributedTo` |
  | Undo | same as wrapped activity | recursive on `object` |
  | Accept/Reject/TentativeAccept/TentativeReject | actor of the wrapped activity | `object.actor` |
  | Add/Remove | the target collection (audience, not author) | `target` |
  """
  def object_implied_actor_ids(activity) do
    type = e(activity, "type", e(activity, :type, nil))
    object = e(activity, "object", e(activity, :object, nil))

    candidates =
      cond do
        # The followed/blocked person is the direct object
        type in ["Follow", "Block"] ->
          [id_or_object_id(object)]

        # For reactions/boosts, the author of the target content is the relevant party
        type in ["Like", "Dislike", "Announce", "EmojiReact"] ->
          # all of them, as `attributedTo` may be a list
          List.wrap(e(object, "attributedTo", nil) || e(object, "actor", nil)) ++
            List.wrap(e(object, :attributedTo, nil) || e(object, :actor, nil))

        # Accept/Reject respond to an activity; check the actor of the wrapped activity
        type in ["Accept", "Reject", "TentativeAccept", "TentativeReject"] ->
          [e(object, "actor", nil) || e(object, :actor, nil)]

        # Undo wraps another activity — recurse one level to reuse the same logic
        type == "Undo" ->
          object_implied_actor_ids(object)

        # Add/Remove: the target collection itself is the audience entity (not its attributedTo/author)
        type in ["Add", "Remove"] ->
          target = e(activity, "target", e(activity, :target, nil))
          [id_or_object_id(target)]

        true ->
          []
      end

    candidates
    |> filter_empty([])
    |> Enum.uniq()
  end

  def local_actor_ids(actors, objects_by_ap_id \\ nil) do
    # TODO: cleaner: and put in AdapterUtils
    # ap_base_uri = ActivityPub.Web.base_url() <> System.get_env("AP_BASE_PATH", "/pub")

    # |> debug("ap_base_uri")

    actors
    |> Enum.map(&id_or_object_id/1)
    |> Enum.reject(&is_local_collection_or_built_in?/1)
    |> Enum.uniq()
    # |> Enum.filter(&String.starts_with?(&1, ap_base_uri))
    # |> debug("before local_actor_ids")
    |> pointers_for_ap_ids(objects_by_ap_id)
    |> filter_empty([])
  end

  @doc """
  Batch-fetch the `ActivityPub.Object`s (with `:pointer`) for a set of actors as a `%{ap_id => object}`
  map, so multiple `local_actor_ids/2` calls (e.g. authors + recipients) can share **one** query.
  """
  def objects_for_actors(actors) do
    actors
    |> Enum.map(&id_or_object_id/1)
    |> Enum.reject(&is_local_collection_or_built_in?/1)
    |> Enum.uniq()
    |> fetch_objects_by_ap_ids()
  end

  @doc """
  Batch-resolve a list of AP IDs to `{ap_id, pointer | pointer_id | character}` tuples in a single
  query (instead of one `get_cached` + `:pointer` preload per actor), to avoid n+1 when checking a
  whole recipient/author set. Pass a pre-fetched `objects_by_ap_id` map (from `objects_for_actors/1`)
  to reuse one query across calls. Misses (e.g. local actors with no `ActivityPub.Object`) fall back
  to the per-id `maybe_pointer_for_ap_id/1`.
  """
  def pointers_for_ap_ids(ap_ids, objects_by_ap_id \\ nil) when is_list(ap_ids) do
    objects_by_ap_id = objects_by_ap_id || fetch_objects_by_ap_ids(ap_ids)

    Enum.map(ap_ids, fn ap_id ->
      case Map.get(objects_by_ap_id, ap_id) do
        %{pointer: %{id: _} = pointer} -> {ap_id, pointer}
        %{pointer_id: pointer_id} when not is_nil(pointer_id) -> {ap_id, pointer_id}
        _ -> maybe_pointer_for_ap_id(ap_id)
      end
    end)
  end

  defp fetch_objects_by_ap_ids(ap_ids) do
    case ap_ids |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        ActivityPub.Object.query(ap_id: ids)
        # through `Object.many/1`, so a row stored as it arrived (`data_received`) comes with its data merged
        |> ActivityPub.Object.many()
        |> repo().maybe_preload(:pointer)
        |> Map.new(fn object -> {e(object, :data, "id", nil), object} end)
    end
  end

  def fetch_pointer_for_ap_id(ap_id) do
    ActivityPub.Object.get_cached(ap_id: ap_id) |> repo().maybe_preload(:pointer)
  end

  def maybe_pointer_for_ap_id(ap_id) do
    case fetch_pointer_for_ap_id(ap_id) do
      {:ok, %{pointer: %{id: _} = pointer}} ->
        {ap_id, pointer}

      {:ok, %{pointer_id: pointer_id}} when not is_nil(pointer_id) ->
        {ap_id, pointer_id}

      _ ->
        with {:ok, character} <- get_local_character_by_ap_id(ap_id) do
          {ap_id, character}
        else
          _ ->
            nil
        end
    end
  end

  def get_or_fetch_pointable_by_ap_id(actor_or_ap_id, opts \\ []) do
    opts =
      opts
      |> Keyword.put(:triggered_by, "get_or_fetch_pointable_by_ap_id")
      |> Keyword.put_new(:skip_boundary_check, true)

    local_instance = Adapter.base_url()
    local_ap_url = ap_base_url()

    with {:error, :not_found} <-
           fetch_pointer_for_ap_id(actor_or_ap_id)
           |> return_pointable(),
         ap_id when is_binary(ap_id) <- the_ap_id(actor_or_ap_id) || {:error, :not_found} do
      if String.starts_with?(ap_id, local_instance) do
        debug(ap_id, "detected local URI, attempting to parse")

        cond do
          # local ULID actor URIs like /pub/person|group|application/<ULID>
          actor_id = actor_pointer_id_from_url(ap_id, local_ap_url) ->
            debug(actor_id, "extracted actor ULID from local ULID actor URI")
            Bonfire.Common.Needles.get(actor_id, opts)

          # Handle local actor URIs like /pub/actors/username
          String.contains?(ap_id, "/actors/") ->
            username = String.trim_leading(ap_id, "#{local_ap_url}/actors/")
            debug(username, "extracted username from local actor URI")
            get_character_by_username(username, opts)

          # Handle local object URIs like /pub/objects/ULID
          # TODO: make this better and extensible
          String.contains?(ap_id, ["/objects/", "/post/", "/discussion/"]) ->
            if pointer_id =
                 pointer_id_from_url(ap_id, local_instance, local_ap_url)
                 |> debug("extracted object ID from local object URI") do
              Bonfire.Common.Needles.get(pointer_id, opts)
            end ||
              {:error, :not_found}

          # Fallback for other local URIs
          true ->
            debug(ap_id, "local URI but unknown format")
            {:error, :not_found}
        end
      else
        debug(ap_id, "assume fetching remote object")
        # FIXME: this should not query the AP db
        # query Character.Peered instead? but what about if we're requesting a remote actor which isn't cached yet?
        ActivityPub.Federator.Fetcher.get_cached_or_fetch_object(ap_id, opts)
        |> debug("got by ap_id")
        |> return_pointable()
      end
    end
  end

  def pointer_id_from_url(
        ap_id,
        local_instance \\ Adapter.base_url(),
        local_ap_url \\ ap_base_url()
      ) do
    if object_id =
         trim_object_prefix(ap_id, local_instance, local_ap_url)
         |> debug("extracted object ID from local object URI") do
      object_id = String.trim_trailing(object_id, "#")
      # TODO: use uid instead of ulid if we switch to UUIDs?
      if Types.is_ulid?(object_id) do
        object_id
      end
    end
  end

  defp trim_object_prefix(url, local_instance, local_ap_url) do
    objects_prefix = "#{local_ap_url}/objects/"
    post_prefix = "#{local_instance}/post/"
    discussion_prefix = "#{local_instance}/discussion/"

    case url do
      ^objects_prefix <> rest -> rest
      ^post_prefix <> rest -> rest
      ^discussion_prefix <> rest -> rest
      _ -> nil
    end
  end

  # The AP-actor-type path segments used by Phase-2 ULID actor URLs (`<base>/pub/<type>/<ULID>`).
  @actor_type_segments ~w(person group organization service application)

  @doc """
  Extracts the ULID from a Phase-2 type-based local actor URL of the form `<base>/pub/<type>/<ULID>`
  (where `<type>` is one of #{inspect(@actor_type_segments)}), including its sub-collection and key
  URLs (`.../<ULID>/inbox`, `.../<ULID>#main-key`). Returns nil for anything else.
  """
  def actor_pointer_id_from_url(ap_id, local_ap_url \\ ap_base_url()) do
    # One clause per AP actor type segment. Everything else (the username scheme `/actors/`, and non-actor URLs like `/objects/` or `/collections/`) falls through to nil.
    case ap_id do
      ^local_ap_url <> "/person/" <> rest -> actor_ulid_from_tail(rest)
      ^local_ap_url <> "/group/" <> rest -> actor_ulid_from_tail(rest)
      ^local_ap_url <> "/organization/" <> rest -> actor_ulid_from_tail(rest)
      ^local_ap_url <> "/service/" <> rest -> actor_ulid_from_tail(rest)
      ^local_ap_url <> "/application/" <> rest -> actor_ulid_from_tail(rest)
      _ -> nil
    end
  end

  # the ULID is the first segment of the tail (drop any /collection suffix or #fragment), or nil
  defp actor_ulid_from_tail(rest) do
    id = rest |> String.split(["/", "#"], parts: 2) |> List.first()
    if Types.is_ulid?(id), do: id
  end

  def get_or_fetch_character_by_ap_id(actor_or_ap_id, opts \\ [])
  def get_or_fetch_character_by_ap_id(%{pointer: %{id: _} = pointer}, _opts), do: {:ok, pointer}

  def get_or_fetch_character_by_ap_id(actor_or_ap_id, opts) do
    local_instance = ap_base_url()

    with {:error, :not_found} <- get_character_by_ap_id(actor_or_ap_id),
         ap_id when is_binary(ap_id) <- the_ap_id(actor_or_ap_id) || {:error, :not_found} do
      # only treat it as a remote ap_id to fetch when it's actually a URL on another instance;
      # a bare username (no scheme) is not a remote URI, so resolve it by username instead
      if String.contains?(ap_id, "://") and not String.starts_with?(ap_id, local_instance) do
        debug(ap_id, "assume fetching remote character")
        # FIXME: this should not query the AP db
        # query Character.Peered instead? but what about if we're requesting a remote actor which isn't cached yet?
        ActivityPub.Actor.get_cached_or_fetch([ap_id: ap_id], opts)
        |> info("got by ap_id")
        |> return_pointable()
      else
        debug(
          ap_id,
          "local AP ID or bare username not in AP object cache, looking up by username"
        )

        get_local_character_by_ap_id(ap_id, local_instance)
      end
    end
  end

  def get_actor_by_ap_id(ap_id, local_instance \\ nil) when is_binary(ap_id) do
    local_instance = local_instance || ap_base_url()
    # only create Peer for remote instances
    if not String.starts_with?(ap_id, local_instance) do
      debug(ap_id, "assume looking up a known remote character")
      # FIXME: this should not query the AP db
      # query Character.Peered instead? but what about if we're requesting a remote actor which isn't cached yet?
      ActivityPub.Actor.get_cached(ap_id: ap_id)
      |> debug("got by ap_id")
    else
      debug(ap_id, "assume looking up a local character")
      get_local_actor_by_ap_id(ap_id)
    end
  end

  def get_local_actor_by_ap_id(ap_id) do
    with {:ok, character} <- get_local_character_by_ap_id(ap_id) do
      character_to_actor(character)
    end
  end

  def get_by_url_ap_id_or_username(q, opts \\ [])

  # a handle with any of the prefixes one is typed with: `@` for a person, `!`, `&` or `+` for a group, as everywhere that reads one
  def get_by_url_ap_id_or_username(<<prefix::utf8, username::binary>>, opts)
      when prefix in ~c"@!&+",
      do: get_or_fetch_and_create_by_username(username, opts)

  def get_by_url_ap_id_or_username("http:" <> _ = url, opts),
    do: get_or_fetch_and_create_by_uri(url, opts)

  def get_by_url_ap_id_or_username("https:" <> _ = url, opts),
    do: get_or_fetch_and_create_by_uri(url, opts)

  def get_by_url_ap_id_or_username(string, opts) when is_binary(string) do
    cond do
      String.contains?(string, "@") ->
        get_or_fetch_and_create_by_username(string, opts)

      true ->
        with {:ok, uri} <- Bonfire.Common.URIs.validate_uri(string) |> debug("uri?") do
          get_or_fetch_and_create_by_uri(URI.to_string(uri), opts)
        else
          _ ->
            # bare domain — treat as instance
            get_or_fetch_and_create_by_uri("https://#{string}", opts)
        end
    end
  end

  def get_or_fetch_and_create_by_username(q, opts \\ []) when is_binary(q) do
    if String.contains?(q, "@") do
      log("AP - get_cached_or_fetch(username: : " <> q)

      ActivityPub.Actor.get_cached_or_fetch([username: q], opts)
      ~> return_pointable()
    else
      log("AP - get_character_by_username: " <> q)
      get_character_by_username(q, opts)
    end
  end

  def get_or_fetch_and_create_by_uri(q, opts \\ []) when is_binary(q) do
    opts = opts |> Keyword.put(:triggered_by, "get_or_fetch_and_create_by_uri")

    # WIP: should support objects, not just characters
    if not String.starts_with?(
         q |> debug("to_fetch"),
         Adapter.base_url()
         #  ap_base_url() |> debug()
       ) do
      # TODO: cleanup
      case URI.parse(q) do
        %{path: path, host: host} = uri when is_nil(path) or path == "/" ->
          log(
            "AP - get_or_fetch_and_create_by_uri - root path URI, check if known AP actor before treating as instance: " <>
              q
          )

          # Some servers (e.g. single-user instances) use the root URL as their AP actor ID.
          # Try local cache first (fast), then network fetch, before falling back to instance circle.
          case get_character_by_ap_id(q) do
            {:ok, actor} ->
              {:ok, actor}

            _ ->
              case fetch_and_return_ap_object(q, opts) do
                {:ok, actor} ->
                  {:ok, actor}

                _ ->
                  log(
                    "AP - get_or_fetch_and_create_by_uri - not found as AP actor, try as instance: " <>
                      q
                  )

                  with {:error, _} <-
                         Bonfire.Federate.ActivityPub.Instances.get_by_domain(host),
                       ret when ret == true or is_map(ret) <-
                         opts[:add_all_domains_as_instances] ||
                           ActivityPub.Instances.scrape_nodeinfo(uri) ||
                           error(:not_found, "Could not find nodeinfo"),
                       {:ok, instance} <-
                         Bonfire.Federate.ActivityPub.Instances.get_or_create(
                           uri
                           |> Map.put(:scheme, "https")
                           |> Map.put(:path, nil)
                           |> URI.to_string()
                         ) do
                    {:ok, instance}
                  end
              end
          end

        _ ->
          log("AP - get_or_fetch_and_create_by_uri - assume remote object with URI : " <> q)
          fetch_and_return_ap_object(q, opts)
      end
    else
      log("AP - uri : assume local : " <> q)
      get_or_fetch_pointable_by_ap_id(q, opts)
    end
  end

  defp fetch_and_return_ap_object(q, opts) do
    case ActivityPub.Federator.Fetcher.fetch_object_from_id(q, opts)
         |> debug("fetch_object_from_id result") do
      {:ok, %{pointer: %{id: _} = pointable} = _ap_object} ->
        {:ok, pointable}

      {:ok, %{pointer_id: _pointer_id} = ap_object} ->
        return_pointable(ap_object, opts)

      {:ok, %ActivityPub.Actor{} = actor} ->
        return_pointable(actor, opts)

      {:ok, %ActivityPub.Object{} = object} ->
        # FIXME? for non-actors
        return_pointable(object, opts)

      # {{:ok, object}, _actor} -> {:ok, object}
      {:ok, object} ->
        {:ok, object}

      e ->
        error(e)
    end
  end

  # expects an ActivityPub.Actor. tries to load the associated object:
  # * if pointer_id is present, use that
  # * else use the id in the object
  def return_pointable(f, opts \\ [skip_boundary_check: true])

  def return_pointable({:ok, fetched}, opts),
    do: return_pointable(fetched, opts)

  # FIXME: privacy
  def return_pointable(fetched, opts) do
    # info(fetched, "fetched")
    case fetched do
      %{pointer: %{id: _} = pointable} ->
        {:ok, pointable}

      %{pointer_id: _id, data: %{"type" => "Tombstone"}} ->
        {:error, :not_found}

      %{pointer_id: id, local: local?, data: %{"type" => type}}
      when is_binary(id) and is_in(type, :supported_actor_types) ->
        case get_character_by_id(id) do
          {:error, :not_found} ->
            # in case the local pointer was deleted
            if local? do
              error(fetched, "local actor not found by username")
              {:error, :not_found}
            else
              debug(fetched, "create remote actor by username")
              create_remote_actor(fetched)
            end

          found ->
            # locality is known from the fetched actor's `local` flag
            found |> Characters.mark_as(if(local?, do: :local, else: :remote))
        end

      %{pointer_id: id, local: local?} when is_binary(id) ->
        with {:error, :not_found} <-
               return_pointer(
                 id,
                 opts
                 |> Keyword.put_new(:skip_boundary_check, true)
               )
               |> debug("return_pointer") do
          # in case the local pointer was deleted
          if local? do
            error(fetched, "local pointer not found by id")
            {:error, :not_found}
          else
            debug(fetched, "re-create pointer for remote")
            Incoming.receive_activity(fetched)
          end
        end

      %ActivityPub.Actor{username: username, local: local?} when is_binary(username) ->
        debug("we have a username")

        case get_character_by_username(ActivityPub.Actor.format_username(fetched), opts) do
          {:error, :not_found} ->
            if local? do
              error(fetched, "local actor not found by username")
              {:error, :not_found}
            else
              debug(fetched, "create remote actor by username")
              create_remote_actor(fetched)
            end

          found ->
            # locality is known from the fetched actor's `local` flag
            found |> Characters.mark_as(if(local?, do: :local, else: :remote))
        end

      _ when is_binary(fetched) ->
        # TODO: support non-characters too
        if is_uid?(fetched) do
          get_character_by_id(fetched, opts)
        else
          get_character(fetched, opts)
          # error(fetched, "Don't know how to find this object")
        end

      %Peered{
        id: pointer_id
      } ->
        # a Peered row means a remote actor
        # TODO: can we reuse the Peered in the final object instead of having to preload it again?
        get_character_by_id(pointer_id, opts)
        |> Characters.mark_as(:remote)

      # nope? let's try and find them from their ap id
      %ActivityPub.Actor{} ->
        create_remote_actor(fetched)

      %ActivityPub.Object{data: %{"type" => type}, local: false}
      when is_in(type, :supported_actor_types) ->
        create_remote_actor(fetched)

      %ActivityPub.Object{local: false} ->
        debug(fetched, "re-create pointer for remote object")
        Incoming.receive_activity(fetched)

      %{"id" => _, "type" => _} = params ->
        debug(params, "got some raw AP json")

        ActivityPub.Federator.Transformer.handle_incoming(params)
        ~> return_pointable(opts)

      %ActivityPub.Object{local: _true, data: %{"id" => ap_id}} ->
        debug(fetched, "local object with no pointer_id")
        get_pointable_by_peered_ap_id(ap_id)

      %ActivityPub.Object{local: _true} ->
        error(fetched, "local object with no pointer_id")

      %{id: _} ->
        debug(fetched, "got some other object")
        {:ok, fetched}

      {:error, :not_found} ->
        error(opts, "no Pointable detected, with opts")
        {:error, :not_found}

      {:error, :is_local} ->
        # TODO?
        {:error, :is_local}

      # the fetch was refused, eg. federation with that instance isn't allowed
      not_allowed when not_allowed in [:not_allowed, {:error, :not_allowed}] ->
        {:error, :not_allowed}

      nil ->
        error(opts, "expected an object, but got nil, with opts")
        {:error, :not_found}

      other ->
        error(other, "unhandled case for return_pointable")
    end
  end

  def return_pointer(id, opts) do
    Bonfire.Common.Needles.get(uid(id), opts)
    # |> info("got")
    # actor_integration_test
    # superset lists: the pointer can be any type (actor-ish or content) — pruned per schema
    |> repo().maybe_preload([:actor, :character, :profile, :post_content], prune: true)

    # |>
    # nope? let's try and find them from their ap id
    # |> debug
  end

  def get_object_or_actor_by_ap_id!(ap_id) when is_binary(ap_id) do
    log("AP - get_object_or_actor_by_ap_id! : " <> ap_id)
    # FIXME?
    from_ok(ActivityPub.Actor.get_cached_or_fetch(ap_id: ap_id)) ||
      ActivityPub.Object.get_cached!(ap_id: ap_id) || ap_id
  end

  def get_object_or_actor_by_ap_id!(ap_id) do
    ap_id
  end

  def get_creator_ap_id(%{creator_id: creator_id})
      when not is_nil(creator_id) do
    log("AP - get_creator_ap_id! : " <> creator_id)

    with {:ok, %{ap_id: ap_id}} <-
           ActivityPub.Actor.get_cached(pointer: creator_id) do
      ap_id
    else
      _ -> nil
    end
  end

  def get_creator_ap_id(_), do: nil

  def get_different_creator_ap_id(%{id: id, creator_id: creator_id} = character)
      when id != creator_id do
    get_creator_ap_id(character)
  end

  def get_different_creator_ap_id(_), do: nil

  def get_context_ap_id(%{context_id: context_id})
      when not is_nil(context_id) do
    log("AP - get_context_ap_id! : " <> context_id)

    with {:ok, %{ap_id: ap_id}} <-
           ActivityPub.Actor.get_cached(pointer: context_id) do
      ap_id
    else
      _ -> nil
    end
  end

  def get_context_ap_id(_), do: nil

  def character_to_actor(nil), do: nil

  def character_to_actor(character) do
    debug(character, "character")

    character_module(character)
    |> info("character_module")
    |> maybe_apply_or(:format_actor, character)

    # with %ActivityPub.Actor{} = actor <-
    #        Bonfire.Common.ContextModule.maybe_apply(
    #          character,
    #          :format_actor,
    #          character
    #        ) do
    #   # TODO: use federation_module instead of context_module?
    #   actor
    # else
    #   e ->
    #     warn(e, "falling back on generic function")
    #     format_actor(character)
    # end
  end

  defp maybe_apply_or(type, fun, args, fallback_fn \\ nil)

  defp maybe_apply_or(type, fun, args, fallback_fn) when is_atom(type) and not is_nil(type) do
    # a changeset error is the function's own answer (eg. the username is taken), not "no such function": running the generic one after it would do the same insert again on the transaction the first had just rolled back, which raised `transaction rolling back` out of `create_remote_actor/1`
    with {:error, e} when not is_struct(e, Ecto.Changeset) <-
           Bonfire.Common.ContextModule.maybe_apply(
             type,
             fun,
             args
           ) do
      warn(e, "falling back on generic function")

      apply_fun_style(fallback_fn || fun, args)
    end
  end

  defp maybe_apply_or(_, fun, args, fallback_fn), do: apply_fun_style(fallback_fn || fun, args)

  # TODO: put in generic place, maybe as part of maybe_apply
  def apply_fun_style(fallback_module \\ __MODULE__, fun, args) do
    case fun do
      fun when is_function(fun) -> apply(fun, List.wrap(args))
      {mod, fun} -> apply(mod, fun, List.wrap(args))
      fun when is_atom(fun) -> apply(fallback_module, fun, List.wrap(args))
      _ -> error("no function to run")
    end
  end

  def actor_collection(actor_id, collection) when is_binary(actor_id) and is_binary(collection) do
    "#{actor_id}/#{collection}"
  end

  def actor_collection(%{} = character, collection) when is_binary(collection) do
    actor_id = Bonfire.Common.URIs.canonical_url(character)
    actor_collection(actor_id, collection)
  end

  # Whether follows of this character are held for approval, which is `manuallyApprovesFollowers` on the wire. Read from the boundary that ENFORCES it (the `activity_pub` circle's `:follow` grant, which `request_before_follow` denies at signup) so the declaration cannot outlive a boundary changed by other means. It is the same question `Follows.check_follow/3` asks before deciding between a follow and a request.
  defp manually_approves_followers?(character, opts \\ []) do
    Bonfire.Boundaries.can?(:activity_pub, :follow, character, opts) != true
  end

  # What an actor declares about its own rules, so remote software can honour them rather than guess. For a group these are the same fields we READ when mirroring a remote community (`Categories.remote_dims/1`), and they come from its dimension slugs so what we advertise cannot drift from what we enforce.
  #
  # `postingRestrictedToMods` is a Lemmy extension that Mbin, PieFed and NodeBB also honour by hiding the compose button, so a moderators-only group that stays silent invites posts it will never accept. 
  # `manuallyApprovesFollowers` is the AS2 field Mastodon reads to show a join as pending. 
  #  `openness` comes from Mobilizon and is more specific, describing JOINING where the AS2 boolean describes FOLLOWING, which is why our own ingest reads it first.
  #
  # Stated either way rather than omitted: an absent flag reads as unknown, not as open.
  @doc """
  The id of a group's moderators collection, or nil when the group does not publish who moderates it: only a group whose own visibility already shows them (the About tab lists moderators to anyone who can see the group) declares it, so the wire never says more than the web does. Read both by the actor's `attributedTo` and by the `Add`/`Remove` sent when its moderators change, so neither names a moderator the other withholds.
  """
  def moderators_collection_ap_id(group, dims \\ nil) do
    dims = dims || Bonfire.Boundaries.Presets.group_dimension_slugs(group)

    if Bonfire.Boundaries.Presets.slug_scope(dims[:visibility]) not in ["members", nil] do
      ActivityPub.Utils.collection_ap_id("moderators", id(group))
    end
  end

  defp actor_declarations(group, "Group") do
    dims = Bonfire.Boundaries.Presets.group_dimension_slugs(group)

    manually_approves? = dims[:membership] == "on_request"

    %{
      # the mod team, as a URI so removing someone changes what the endpoint serves rather than sticking in every remote's cache
      "attributedTo" => moderators_collection_ap_id(group, dims)
    }
    |> Enums.filter_empty(%{})
    |> Map.merge(%{
      # an ARCHIVED group accepts nothing from anyone (`soft_delete/2` locks it), which this field is the only way to say. Read from the archive flag rather than from boundaries on purpose: a circle-level check cannot tell a locked group from one only its MEMBERS may post in, and marking the latter restricted would hide the compose button from people who can in fact post
      "postingRestrictedToMods" => dims[:participation] == "moderators",
      # or not is_nil(e(group, :deleted_at, nil)),
      # ^ commented out 2026-10-18: archiving now marks the group's pointer deleted, so an archived group has no row to read this from and is served as its tombstone rather than as an actor declaring anything
      "manuallyApprovesFollowers" => manually_approves?,
      # whether peers should list it, from whether the fediverse may `see` it here (an unlisted visibility grants read but not see), so what we declare can't drift from what we enforce. Overrides the user-level `undiscoverable` setting `do_format_actor/2` puts in, which says nothing about a group. Lemmy 1.0 reads `false` as Unlisted
      "discoverable" => Bonfire.Boundaries.can?(:activity_pub, :see, group) == true,
      # a content warning on the whole group, which Lemmy, PieFed and Mbin read as NSFW (and then mark every post in it so). Sent as `false` too, so a peer clears its copy on an `Update`. A topic sends its own mark, not its parent's
      "sensitive" =>
        maybe_apply(Bonfire.Classify.Categories, :sensitive?, [group], fallback_return: false) ==
          true
    })
    # what kind of category it is, so another Bonfire mirrors a group as a group and a topic as a topic (`Bonfire.Classify.Categories.remote_type/1` reads it)
    |> Map.merge(category_kind_declarations(group, dims))
  end

  # Any other actor declares only the follow rule, the one boundary of its own a Person states on the wire. Skipped for a remote actor, whose own instance is the authority on it and whose local boundaries here answer a different question.
  defp actor_declarations(character, _type) do
    if is_local?(character) do
      %{"manuallyApprovesFollowers" => manually_approves_followers?(character)}
    else
      %{}
    end
  end

  # A TOPIC is followed rather than joined, and belongs to a group: it names that group with FEP-9b2b's `broader` and its scheme (`inScheme`), declares the group's membership as its own only when that parent has one (its members are who may take part), and says nothing about joining (no `openness`, no `acceptsJoins`)
  # TODO: a topic's `broader` (and the `members` it declares) may name a parent group kept off the fediverse, which then shows up by name: leave the parent out when the AP routes would not serve it (`Adapter.federate_actor?/3` with the parent as `by_actor`)
  defp category_kind_declarations(%{type: :topic} = topic, _dims) do
    parent = category_parent(topic)

    %{
      "inScheme" => "https://w3id.org/fep/9b2b#Topic",
      "broader" => broader(parent),
      "members" =>
        if(e(parent, :type, nil) == :group,
          do: ActivityPub.Utils.collection_ap_id("members", id(parent))
        )
    }
    |> Enums.filter_empty(%{})
  end

  # A GROUP has members of its own, people join it (`acceptsJoins`, as Smithereen says it and reads it to offer Join), and says how (`openness`). It lists the topics and subgroups in it (`narrower`). A subgroup also names the group it is in, as a topic does
  defp category_kind_declarations(group, dims) do
    %{
      # declared whatever it holds, since a URL that appeared with the first topic would need an actor `Update` to announce. Serving it lists only the children the fediverse may see (`Categories.collection_items/2`)
      "narrower" => ActivityPub.Utils.collection_ap_id("narrower", id(group)),
      # declared whatever the visibility, since the URI says nothing about who is in it (serving it is what checks visibility, see `Categories.collection_items/2`). Declaring one is how a remote server tells that membership here is not following, as with Mobilizon and Smithereen, unlike the threadiverse
      "members" => ActivityPub.Utils.collection_ap_id("members", id(group)),
      "capabilities" => %{"acceptsJoins" => true},
      # how many members there are, which a mirror reads to decide whether to copy the list (Mobilizon states it as `memberCount` too); one count query for each actor document built
      "memberCount" =>
        maybe_apply(Bonfire.Classify.Categories, :members_count, [group], fallback_return: nil),
      "openness" =>
        case dims[:membership] do
          "on_request" -> "moderated"
          "invite_only" -> "invite_only"
          _ -> "open"
        end,
      "broader" => broader(category_parent(group))
    }
    |> Enums.filter_empty(%{})
  end

  # the category a topic or subgroup is in, loaded as what it is (through the tree it may come as a bare pointer, without its `type`)
  defp category_parent(category) do
    with parent_id when is_binary(parent_id) <-
           category |> repo().maybe_preload(:tree) |> e(:tree, :parent_id, nil),
         true <- parent_id != id(category),
         {:ok, parent} <- Bonfire.Common.Needles.get(parent_id, skip_boundary_check: true) do
      parent
    else
      _ -> nil
    end
  end

  # FEP-9b2b's `broader`: the parent's actor
  defp broader(nil), do: nil

  defp broader(parent) do
    case ActivityPub.Actor.get_cached(pointer: parent) do
      {:ok, %{ap_id: parent_ap_id}} -> parent_ap_id
      _ -> nil
    end
  end

  def format_actor(user_etc, type \\ "Person")

  def format_actor(%struct{id: _pointer_id} = user_etc, type) when struct in @types_characters do
    do_format_actor(user_etc, type)
  end

  # a (virtual) pointer to a character — e.g. from a batched `Needles.list!`, which doesn't cast
  # virtual pointables — isn't itself a character struct. If its type matches a character schema,
  # cast it to that struct (a no-DB struct cast for virtuals) and format.
  def format_actor(%Pointer{table_id: table_id} = pointer, type) do
    with {:ok, schema} when schema in @types_characters <- Needle.Tables.schema(table_id) do
      do_format_actor(pointer, type)
    else
      _ ->
        warn(pointer, "pointer type is not a character, cannot format_actor to #{type}")
        nil
    end
  end

  def format_actor(%struct{}, type) do
    warn(struct, "unsupported character type for format_actor to type #{type}")
    nil
  end

  def format_actor(struct, type) do
    warn(struct, "unsupported character type for format_actor to type #{type}")
    nil
  end

  defp do_format_actor(%{} = user_etc, type) do
    # storm attribution: local-actor formatting runs several preloads per call, on every AP-JSON
    # render (actor endpoint cache miss + embedding the author in each outgoing activity). StormRecorder.
    Logger.metadata(action: "format_actor")

    user_etc =
      repo().maybe_preload(
        user_etc,
        # `:shared_user` is needed so `canonical_url` can tell an organisation (shared user)
        # from a person and emit the right `/pub/<type>/<ULID>` — the id must be computed from
        # a struct that carries it (see Bonfire.Common.URIs `shared_user?/1`).
        # superset list: actors can be Users, Categories, etc — `prune: true` fits it per schema
        [:shared_user, character: [:peered]],
        prune: true
      )

    local? = if e(user_etc, :character, :peered, nil), do: false, else: true
    id = Bonfire.Common.URIs.canonical_url(user_etc)

    if local? do
      user_etc =
        repo().maybe_preload(
          user_etc,
          [
            :settings,
            :actor,
            # :tags,
            :extra_info,
            # a group's or topic's sensitive mark, for `actor_declarations/2`
            :sensitive,
            profile: [:image, :icon],
            character: [
              # FIXME? should we used aliased, aliased, or a cross-reference of both?
              aliases: [object: [:character]]
              # aliased: [object: [:character]]
            ]
          ],
          # superset list: actors can be Users, Categories, etc — `prune: true` fits it per schema
          prune: true
        )
        # |> Bonfire.Common.Needles.Preload.maybe_preload_nested_pointers([character: [aliases: [:object]]])
        |> debug("preloaded_user_etc")

      # icon = maybe_format_image_object_from_path(Bonfire.Files.IconUploader.remote_url(user_etc.profile.icon))
      # image = maybe_format_image_object_from_path(Bonfire.Files.ImageUploader.remote_url(user_etc.profile.image))

      icon = maybe_format_image_object_from_path(Media.avatar_url(user_etc))
      image = maybe_format_image_object_from_path(Media.banner_url(user_etc, fallback: false))

      base_url = Bonfire.Common.URIs.base_url()
      ap_base_path = Bonfire.Common.Config.get(:ap_base_path, "/pub")

      aliases =
        case e(user_etc, :character, :aliases, [])
             |> Enum.map(&(ed(&1, :object, :character, nil) || ed(&1, :object, nil)))
             |> Enum.reject(&is_nil/1) do
          [] ->
            %{}

          list ->
            list
            # |> IO.inspect(label: "objjj")
            |> Bonfire.Common.Needles.list!(skip_boundary_check: true)
            |> Enum.group_by(fn
              %struct{} ->
                struct

              other ->
                warn(other, "unsupported data")
                :unknown
            end)
            # preload the locality/typing assocs `canonical_url` needs, per struct (see helper)
            |> Map.new(fn {struct, objects} ->
              {struct, preload_alias_locality(struct, objects)}
            end)
        end

      # |> IO.inspect(label: "aliaases")

      # aliased = e(user_etc, :character, :aliased, nil)

      location = e(user_etc, :profile, :location, nil)

      # TODO: actual update time?
      updated_at = NaiveDateTime.utc_now(Calendar.ISO)

      data =
        %{
          "type" => type,
          "id" => id,
          "inbox" => actor_collection(id, "inbox"),
          "outbox" => actor_collection(id, "outbox"),
          "followers" => actor_collection(id, "followers"),
          "following" => actor_collection(id, "following"),
          "preferredUsername" => e(user_etc, :character, :username, nil),
          "name" => e(user_etc, :profile, :name, nil) || e(user_etc, :character, :username, nil),
          "summary" => Text.maybe_markdown_to_html(e(user_etc, :profile, :summary, nil)),
          "alsoKnownAs" =>
            if(also_known = Map.get(aliases, Bonfire.Data.Identity.Character),
              do: alias_actor_ids(also_known)
            ),
          "icon" => icon,
          "image" => image,
          "location" =>
            if(location,
              do: %{
                "name" => location,
                "type" => "Place"
                # "longitude"=> 12.34,
                # "latitude"=> 56.78,
              }
            ),
          "attachment" =>
            ([
               maybe_attach_property_value(
                 :website,
                 e(user_etc, :profile, :website, nil)
               ),
               maybe_attach_property_value(
                 l("Location"),
                 location
               )
             ] ++ alias_maybe_attach_property_values(Map.get(aliases, Bonfire.Files.Media)))
            |> filter_empty(nil),
          "endpoints" => %{
            "sharedInbox" => base_url <> ap_base_path <> "/shared_inbox",
            "oauthAuthorizationEndpoint" => base_url <> "/oauth/authorize",
            "oauthRegistrationEndpoint" => base_url <> "/api/v1/apps",
            "oauthTokenEndpoint" => base_url <> "/oauth/token",
            "proxyUrl" => base_url <> ap_base_path <> "/proxy_remote_object"
          },
          # whether user should appear in directories and search engines
          # TODO: derive from a boundary check (eg. `can?(:activity_pub, :see, user_etc)`) rather than the setting, as `actor_declarations/2` does for groups, so what we declare can't drift from what the profile's boundaries enforce. Part of https://github.com/bonfire-networks/bonfire-app/issues/883
          "discoverable" =>
            Bonfire.Common.Settings.get([Bonfire.Me.Users, :undiscoverable], nil,
              current_user: user_etc
            ) !=
              true,
          "indexable" => Bonfire.Common.Extend.module_enabled?(Bonfire.Search.Indexer, user_etc),
          # MLS-over-ActivityPub: advertise a stable, dereferenceable keyPackages collection id
          # (served by `ActivityPub.Web.ActivityPubController.collection/2`, backed by the lib's
          # GenericCollectionStore) rather than embedding a mutable blob in the actor — so the
          # actor cache never churns as single-use key packages rotate.
          "keyPackages" =>
            if(Bonfire.Common.Extend.module_enabled?(Bonfire.Encrypt, user_etc),
              do: ActivityPub.Utils.collection_ap_id("keyPackages", user_etc.id)
            ),
          # MLS-over-ActivityPub: the `mls:messages` collection of received MLS activities (host-domain
          # actor-scoped, served owner-only) so E2EE clients can skip scanning the inbox
          "mls:messages" =>
            if(Bonfire.Common.Extend.module_enabled?(Bonfire.Encrypt, user_etc),
              do: actor_collection(id, "mls_messages")
            ),
          # Mastodon-compatible `featured` collection (the actor's pinned objects), owned by Pins
          "featured" =>
            if(Bonfire.Common.Extend.module_enabled?(Bonfire.Social.Pins, user_etc),
              do: ActivityPub.Utils.collection_ap_id("featured", user_etc.id)
            ),
          # MUST carry a timezone: AS2 dates are xsd:dateTime and strict consumers reject a naive one, Lemmy (chrono RFC3339) fails the WHOLE actor with "premature end of input", which blocks every interaction with Lemmy instances
          "updated" =>
            updated_at
            |> DateTime.from_naive!("Etc/UTC")
            |> DateTime.to_iso8601()
        }

      # |> debug("data")

      %Actor{
        id: user_etc.id,
        data: Map.merge(data, actor_declarations(user_etc, type)),
        # a user has the actor mixin on itself; a group (and any other character) keeps it under its character
        keys:
          e(user_etc, :actor, :signing_key, nil) ||
            e(user_etc, :character, :actor, :signing_key, nil),
        local: local?,
        ap_id: id,
        pointer: user_etc,
        pointer_id: user_etc.id,
        username: e(user_etc, :character, :username, nil),
        deactivated: false,
        updated_at: updated_at
      }
      |> debug("actor formatted")
    else
      with {:error, :not_found} <- Actor.get_cached(pointer: user_etc),
           {:error, :not_found} <- Actor.get_cached(ap_id: id) do
        error(user_etc, "Could not find remote Actor")
      end
    end
  end

  # Actor aliases serialise into `alsoKnownAs` via `canonical_url`, which reads an actor's locality
  # from `:peered` (a bare Character carries it top-level) — so a REMOTE alias emits the remote's
  # real ap_id, not a local-scheme URL (which would break the incoming-Move `alsoKnownAs` match) —
  # and types the URL scheme (person vs org) from the user's `:shared_user`. Non-actor aliases
  # (e.g. a `Media` link) need nothing extra here.
  defp preload_alias_locality(Bonfire.Data.Identity.Character, objects),
    do: repo().maybe_preload(objects, [:peered, user: [:shared_user]])

  defp preload_alias_locality(_struct, objects), do: objects

  defp alias_actor_ids(aliases) when is_list(aliases) and aliases != [],
    do: Enum.map(aliases, &alias_actor_ids/1)

  defp alias_actor_ids(%{} = o), do: Bonfire.Common.URIs.canonical_url(o)
  defp alias_actor_ids(_), do: []

  defp alias_maybe_attach_property_values(aliases) when is_list(aliases) and aliases != [] do
    Enum.map(aliases, fn o ->
      uri = alias_link_url(o)

      maybe_attach_property_value(
        ed(o, :metadata, "label", nil) || ed(o, :media_type, nil) || ed(o, :username, nil) ||
          URIs.display_url(uri),
        uri
      )
    end)
  end

  defp alias_maybe_attach_property_values(_), do: []

  # a link alias (eg. ORCID or a website) is shown as the address it links to, not as Bonfire's copy of it
  defp alias_link_url(%{__struct__: Bonfire.Files.Media} = media),
    do: Bonfire.Common.Media.media_url(media)

  defp alias_link_url(o), do: Bonfire.Common.URIs.canonical_url(o)

  def create_remote_actor({:ok, a}),
    do: create_remote_actor(a)

  def create_remote_actor(%ActivityPub.Actor{} = actor) do
    # storm attribution: remote-user creation spikes when boosts arrive from never-seen actors (StormRecorder)
    Logger.metadata(action: "create_remote_actor")
    actor_type = rewrite_actor_type(actor.data["type"], actor.data["id"])
    character_module = character_module(actor_type)

    log(
      "AP - create_remote_actor of type #{actor_type}#{if actor_type != actor.data["type"], do: " (rewritten from #{actor.data["type"]})"} with module #{character_module}"
    )

    debug(actor)

    # username = actor.data["preferredUsername"] <> "@" <> Bonfire.Common.URIs.base_domain(actor.data["id"])
    username = actor.username || actor.ap_id
    name = actor.data["name"]
    name = if empty?(name), do: username, else: name

    declarations = Adapter.remote_declarations(actor.data)

    with {:error, :not_found} <- get_character_by_username(username),
         # a handle that folds to one already held (`Character.hash/1` drops underscores and folds look-alikes, so `jan_beta` and `janbeta` on one instance are one to us) is asked about first, not left to the insert: when this runs inside another transaction (a new group creating its moderators), the failed insert dooms THAT one too, and the group is lost with it. Answered as an error, which `sync_remote_moderators/3` skips
         true <-
           Characters.username_available?(username) ||
             warn(
               {:error, :username_taken},
               "the handle of #{username} folds to one already held"
             ),
         # the group it names as its parent (a topic or subgroup's `broader`), resolved BEFORE the transaction below, so a parent we don't hold yet is made (or fails) in its own, rather than aborting this one and leaving the child unmirrored
         # only a category module has one, so not `maybe_apply/4`, which warns of a missing function on every person we mirror
         remote_parent <-
           if(function_exported?(character_module, :remote_parent, 2),
             do: character_module.remote_parent(declarations, actor.data["id"])
           ),
         {:ok, user_etc} <-
           repo().transact_with(fn ->
             with {:ok, peer} <-
                    Bonfire.Federate.ActivityPub.Instances.get_or_create(actor),
                  {:ok, user_etc} <-
                    maybe_apply_or(
                      character_module,
                      [:create_remote, :create],
                      [
                        %{
                          character: %{
                            username: username
                          },
                          profile: %{
                            name: name,
                            summary: actor.data["summary"],
                            location: e(actor.data["location"], "name", nil)
                          },
                          peered: %{
                            peer_id: peer.id,
                            # peer: peer,
                            canonical_uri: actor.data["id"]
                          }
                        },
                        [
                          local: false,
                          #  several AS2 types share one context module (Service/Application/Organization all map to SharedUsers), so pass the type along, since picking the module discards which one it was
                          actor_type: actor_type,
                          # what the actor declares about ITSELF, which the flattened profile params
                          # above don't carry. Same shape as the update path in `Adapter`, so a
                          # character module reads one thing however the actor reached us
                          remote_declarations: declarations,
                          remote_parent: remote_parent,
                          # FIXME: don't query again (Instances.get_or_create already has)
                          custom_circles: [
                            silence_my_instance:
                              from_ok(
                                Extend.maybe_module(Bonfire.Boundaries.Circles).get_or_create_stereotype_circle(
                                  peer,
                                  :silence_me
                                )
                              )
                          ]
                        ]
                      ],
                      # FIXME: should not depend on Users for fallback
                      &Bonfire.Me.Users.create_remote/2
                    ),
                  {:ok, _object} <-
                    ActivityPub.Object.update_existing(actor.id, %{
                      pointer_id: user_etc.id
                    }) do
               {:ok, user_etc}
             end
           end) do
      # debug(user_etc, "user created")

      # maybe save a Peer for instance and Peered URI
      Bonfire.Federate.ActivityPub.Peered.save_canonical_uri(
        user_etc,
        actor.data["id"],
        type: :actor
      )
      |> debug("saved peered")

      # and onto the struct, which was loaded before it and so carries `character.peered` as nil, read as local by the `update_remote_actor` below and by `Characters.mark_as/2` (whose `maybe_preload` keeps a loaded nil)
      user_etc = repo().preload(user_etc, [character: [:peered]], force: true)

      maybe_add_aliases(user_etc, e(actor, :data, "alsoKnownAs", nil))

      # save remote discoverability & indexing flags as user settings, mirroring what local signup does in `Bonfire.Me.Users.create/2` so the same consent check in `Bonfire.Search.maybe_index/3` applies to remote authors
      user_etc = maybe_save_remote_privacy_flags(user_etc, actor.data)

      # do this after the transaction, in case of timeouts downloading the images
      icon_id =
        maybe_create_icon_object(
          maybe_apply(Bonfire.Files.Media, :extract_ap_icon_url, [actor.data["icon"]],
            fallback_return: nil
          ),
          user_etc
        )

      # |> debug
      banner_id =
        maybe_create_image_object(
          maybe_apply(Bonfire.Files.Media, :extract_ap_icon_url, [actor.data["image"]],
            fallback_return: nil
          ),
          user_etc
        )

      # a module may create without updating (eg. SharedUsers, for Service actors such as Lemmy bots), so fall back to `Users` as creation does, rather than dropping the avatar and banner
      with {:ok, updated_user} <-
             maybe_apply_or(
               character_module,
               [:update_remote_actor, :update],
               [
                 user_etc,
                 %{"profile" => %{"icon_id" => icon_id, "image_id" => banner_id}}
               ],
               # FIXME: should not depend on Users for fallback
               &Bonfire.Me.Users.update_remote_actor/2
             ) do
        {:ok, Characters.mark_as(updated_user, :remote)}
      else
        _ ->
          {:ok, Characters.mark_as(user_etc, :remote)}
      end
    else
      {:error, reason} = error ->
        maybe_made_by_another_request(actor, reason) || error

      other ->
        other
    end
  end

  def create_remote_actor(%{ap_id: ap_id}) when is_binary(ap_id),
    do: create_remote_actor(ap_id)

  def create_remote_actor(%{"id" => ap_id}) when is_binary(ap_id),
    do: create_remote_actor(ap_id)

  def create_remote_actor(ap_id) when is_binary(ap_id) do
    case ActivityPub.Object.get_cached!(ap_id: ap_id) do
      %ActivityPub.Object{} = object ->
        object

      _ ->
        ActivityPub.Object.normalize(ap_id)
    end
    #  |> debug
    |> create_remote_actor()
  end

  # def create_remote_actor(%{pointer_id: pointer_id}) when is_binary(pointer_id), do: ActivityPub.Object.get_cached!(pointer: pointer_id) |> create_remote_actor()
  def create_remote_actor(%ActivityPub.Object{} = object),
    do:
      ActivityPub.Actor.format_remote_actor(object)
      |> debug("cfa")
      |> create_remote_actor()

  @doc """
  Maps a remote actor's `discoverable` and `indexable` properties onto the same user settings
  that local signup writes, and returns the updated user.

  Absent properties leave the corresponding setting untouched, so a server that doesn't send them
  gets the local defaults rather than an opt-out it never asked for.
  """
  def maybe_save_remote_privacy_flags(user_etc, %{} = data) do
    maybe_apply(
      Bonfire.Me.Users,
      :put_privacy_settings,
      [
        user_etc,
        [
          undiscoverable: opted_out?(data["discoverable"]),
          unindexable: opted_out?(data["indexable"])
        ]
      ],
      fallback_return: user_etc
    )
  end

  def maybe_save_remote_privacy_flags(user_etc, _), do: user_etc

  # only an explicit opt-out writes a setting: absent or affirmative properties return `nil` so the local defaults stand, and remote actor creation (a hot path) doesn't do a settings write each time
  defp opted_out?(value) when value in ["false", false, "no"], do: true
  defp opted_out?(_), do: nil

  # Another request can make the same actor while this one does (eg. two signed fetches at once from someone we haven't met, each fetching the signer to get their key). Both find no character, and the character's unique username lets only one insert through: ours waits on it, then fails and rolls back, or, if the other one committed between the two checks in `create_remote_actor/1`, the handle is already taken. Either way the actor exists, so it is read back and returned as if made here. Only when it is the same actor, the one whose `Peered` holds this AP id: a different actor holding the handle (or one it folds to) stays an error, as does any other failure.
  defp maybe_made_by_another_request(actor, reason) do
    if username_taken?(reason) do
      case get_pointable_by_peered_ap_id(actor.data["id"]) do
        {:ok, character} ->
          info(actor.data["id"], "another request made this actor at the same time, use it")
          {:ok, Characters.mark_as(character, :remote)}

        _ ->
          nil
      end
    end
  end

  defp username_taken?(:username_taken), do: true

  # after a failed insert, Postgres refuses every query until the transaction ends, so the actor can't be read back when ours ran inside a caller's transaction (a new group creating its moderators); that one is lost either way
  defp username_taken?(%Ecto.Changeset{changes: %{character: %Ecto.Changeset{errors: errors}}}) do
    not repo().in_transaction?() and
      Enum.any?(errors, fn {field, {_message, opts}} ->
        field in [:username, :username_hash] and opts[:constraint] == :unique
      end)
  end

  defp username_taken?(_), do: false

  @doc """
  Checks whether two actors share a verified alias relationship by consulting AP actor data
  from the cache. Returns true if any of the following holds:
  - `target_actor.alsoKnownAs` contains `local_ap_id`
  - `target_actor.movedTo` == `local_ap_id`
  - `local_actor.alsoKnownAs` contains `target_actor.ap_id`

  Returns false (not a crash) when actor data is missing or unreachable.
  """
  def also_known_as?(local, target) when is_struct(local),
    do: also_known_as?(Bonfire.Common.URIs.canonical_url(local), target)

  def also_known_as?(local_ap_id, target) when is_binary(local_ap_id) do
    case ActivityPub.Actor.get_cached(pointer: target) do
      {:ok, %{ap_id: target_ap_id, data: target_data}} ->
        # Verification semantics (#2042):
        # - `movedTo` is functional and consequential — in the Mastodon migration flow it's only
        #   set on the OLD actor AFTER the destination consented (via its `alsoKnownAs`) and
        #   followers actually moved. So a `movedTo` between the two (in either direction) already
        #   encodes a completed, verified handshake and is self-sufficient.
        # - `alsoKnownAs` is a freely-settable list with no consequence (adding any handle as an
        #   alias puts it in YOUR OWN `alsoKnownAs`), so it only verifies when BOTH actors list
        #   each other — a one-sided claim must NOT show a 'verified' badge.
        ActivityPub.Actor.moved_to?(target_data, local_ap_id) or
          case ActivityPub.Actor.get_cached(ap_id: local_ap_id) do
            {:ok, %{data: local_data}} ->
              ActivityPub.Actor.moved_to?(local_data, target_ap_id) or
                (ActivityPub.Actor.also_known_as?(local_ap_id, target_data) and
                   ActivityPub.Actor.also_known_as?(target_ap_id, local_data))

            _ ->
              false
          end

      _ ->
        false
    end
  end

  def maybe_add_aliases(user_etc, aliases) do
    case aliases do
      nil ->
        debug("no alsoKnownAs provided")

      [] ->
        debug("empty alsoKnownAs provided")

      _ when is_list(aliases) ->
        Enum.each(aliases, &maybe_add_aliases(user_etc, &1))

      target ->
        debug(target, "add alsoKnownAs provided")

        get_or_fetch_character_by_ap_id(target)
        ~> Bonfire.Social.Graph.Aliases.add(user_etc, ...)
        |> debug("added??")
    end
  end

  @doc """
  The AS2 type to handle an incoming actor as, which is usually just the type it declared.

  Some implementations federate a group as a bot account, so the document says `Service` while the thing is really a forum. Nothing in the document distinguishes those from an ordinary bot, so an instance admin can allowlist the actors to treat differently, keyed by `{declared type, local type}`:

      config :bonfire_federate_activitypub, :rewrite_actor_types, [
        {{"Service", "Group"}, ["fedigroups.social", "https://example.org/users/just_this_one"]}
      ]

  An entry is either a host (matching every actor on that instance) or a full actor URI (matching only that actor). Only local handling changes: the stored AP object keeps the type the remote sent, as our record of what was actually received.

  ## Configuring it

  Type names are strings on both sides of the pair, matching the AS2 type verbatim.

  The default (declared in `Bonfire.Federate.ActivityPub.RuntimeConfig`) covers the one case known in the wild: FediGroups-style bots on `fedigroups.social`, which federate as `Service` while really being forums. Shipping a default means this works out of the box rather than needing an obscure config key.

  Operators can override per type pair via env, `AP_REWRITE_ACTOR_TYPES_<DECLARED>_<LOCAL>`, comma-separated:

      AP_REWRITE_ACTOR_TYPES_SERVICE_GROUP=fedigroups.social,https://example.org/users/just_this_one

  Overrides are PER PAIR, not wholesale: setting `…_APPLICATION_GROUP` leaves the `Service`→`Group` default alone, and only `…_SERVICE_GROUP` can change that one. Set a pair to `none` to drop it, which is how to opt out of the shipped default.

  ⚠️ There is no in-place conversion: an actor already ingested as a User before its host was allowlisted stays a User.
  """
  def rewrite_actor_type(type, ap_id) when is_binary(type) and is_binary(ap_id) do
    (Config.get_ext(:bonfire_federate_activitypub, :rewrite_actor_types, []) || [])
    |> Enum.find_value(type, fn {{from, to}, matchers} ->
      if from == type and actor_matches?(ap_id, matchers), do: to
    end)
  end

  def rewrite_actor_type(type, _ap_id), do: type

  defp actor_matches?(ap_id, matchers) when is_list(matchers) do
    host = URI.parse(ap_id).host
    Enum.any?(matchers, &(&1 == ap_id or &1 == host))
  end

  defp actor_matches?(_ap_id, _matchers), do: false

  def character_module(%{__struct__: Needle.Pointer} = struct),
    do: Types.object_type(struct) |> character_module()

  def character_module(%{__struct__: type}), do: character_module(type)
  def character_module(%{__typename: type}), do: character_module(type)

  def character_module(type) when is_atom(type) or is_binary(type) do
    with {:ok, module} <-
           Bonfire.Federate.ActivityPub.FederationModules.federation_module(type),
         # the registry holds the declared modules, enabled or not
         {:module_enabled, true} <-
           {:module_enabled, Bonfire.Common.Extend.module_enabled?(module)} do
      module
    else
      e ->
        log("AP - federation module not found (#{inspect(e)}) for type `#{type}`")

        # fallback?
        # Bonfire.Me.Users
        nil
    end
  end

  @doc """
  Determines the ActivityPub addressing for an outgoing object, from its boundaries.

  Returns `%{to: [...], cc: [...], bcc: [...], mentions: [...]}`, where the lists of addresses are AP ids and `mentions` are `ActivityPub.Actor` structs that should ALSO be rendered as `Mention` tags.

  The distinction between `cc` and `bcc` is deliberate:

    * `cc` holds recipients it is fine for every receiving instance to see — the mentioned actors and the thread/reply-to authors, all of whom are already discoverable from the thread
    * `bcc` holds the boundary-granted recipients (e.g. members of a circle a custom boundary grants see+read to). Keeping them out of `cc` avoids leaking circle membership to every recipient's instance; `ActivityPub.Federator.Transformer.preserve_privacy_of_outgoing/3` narrows `bcc` to each target instance at delivery time.

  Addressing them at all is what stops a circle-scoped post shipping with an empty audience, which `Bonfire.Federate.ActivityPub.BoundariesMRF` drops inside `ActivityPub.Object.insert` before any AP object is written.

  Boundary-granted recipients are only those who are ALSO followers of the author: delivery stays gated on mentioned-or-following. See `external_recipients_for_object/3`.

  Options:

    * `:cc` — extra AP ids to append to `cc` (e.g. FEP-044f quote authorisation)
    * `:verb` — what is being published. For an edit (`:edit`, `:update`) the remote followers of the group the object is in are added to `bcc`, so the edit reaches them directly as well as through the group's `Announce` of it (see `maybe_put_group_followers_bcc/2`). Every publisher that builds its recipients here gets that by passing its verb.
  """
  def determine_recipients(subject, object, is_public?, opts \\ []) do
    mentioned_characters =
      maybe_apply(Bonfire.Social.Tags, :list_tags_mentions, [object, subject],
        fallback_return: []
      )

    mentions =
      mentioned_characters
      |> ActivityPub.Actor.list_cached()
      |> debug("mentions to actors")

    thread_creator =
      e(object, :replied, :thread, :created, :creator, nil) ||
        e(object, :replied, :thread, :created, :creator_id, nil)

    reply_to_creator =
      e(object, :replied, :reply_to, :created, :creator, nil) ||
        e(object, :replied, :reply_to, :created, :creator_id, nil)

    # TODO: should we just include ALL thread participants?
    cc =
      [reply_to_creator, thread_creator]
      |> Enums.uniq_by_id()
      |> Enum.reject(&(id(&1) == id(subject)))
      |> ActivityPub.Actor.list_cached()
      |> Enum.concat(mentions)
      |> Enums.uniq_by_id()
      |> Enum.map(& &1.ap_id)
      |> Enum.concat(List.wrap(opts[:cc]))
      |> Enum.uniq()
      |> debug("direct_recipients")

    audience = if audience_suits?(object, is_public?), do: maybe_determine_audience(object)

    %{
      to: if(is_public?, do: [public_uri()], else: []),
      # a group is addressed as well as named: Lemmy reads addressing from `to`/`cc` alone, so a post
      # carrying the group only in `audience` is delivered and then not filed. `audience` is a scalar (see `maybe_determine_audience/1`) but addressing is always a list
      cc: Enum.uniq(cc ++ List.wrap(audience)),
      bcc: if(is_public?, do: [], else: boundary_granted_recipients(subject, object)),
      mentions: mentions,
      # the same mentions as local characters rather than AP actors, for what needs them locally (eg. `ap_prepare_outgoing_interaction_policy/3` checking what they may do)
      mentioned_characters: mentioned_characters,
      audience: audience
    }
    |> then(fn recipients ->
      if opts[:verb] in [:edit, :update, :delete],
        do:
          recipients
          |> maybe_put_group_followers_bcc(object)
          |> maybe_put_quote_participants_bcc(object),
        else: recipients
    end)
    |> debug("determined recipients")
  end

  @doc """
  Puts addressing onto outgoing activity params, on the activity AND its object.

  Every addressing field belongs in both places, and each publisher used to assemble them by hand, so adding one meant editing every caller — and missing one meant a whole object type federating wrong. `audience` was exactly that: easy to add for posts and forget for polls and media, where a link post is the single most common thing the threadiverse federates.

  Takes what `determine_recipients/4` returned, which the caller usually needs anyway for `mentions` while building the object.
  """
  def put_addressing(params, subject, object, is_public?, opts \\ []),
    do: put_addressing(params, determine_recipients(subject, object, is_public?, opts))

  @doc """
  Same as `put_addressing/5`, for a caller that already has the recipients.

  Publishers that build their object from `mentions` (posts, polls) have to call `determine_recipients/4` first anyway, and it does real work (resolving tags to actors, and querying boundary-granted recipients) so they pass what they got rather than having it computed twice.
  """
  def put_addressing(params, %{} = recipients) do
    to = recipients[:to] || []

    params
    |> Map.put(:to, to)
    |> Map.update(:additional, addressing(%{}, recipients), &addressing(&1 || %{}, recipients))
    |> Map.update(:object, nil, fn
      %{} = object -> object |> addressing(recipients) |> Map.put("to", to)
      other -> other
    end)
  end

  defp addressing(map, recipients) do
    map
    |> Map.put("cc", recipients[:cc] || [])
    |> Enums.maybe_put("bcc", recipients[:bcc])
    # FEP-1b12's marker for "this belongs to that group". On the object as well as the activity:
    # Lemmy puts it on the `Page` too, while Friendica puts it ONLY on the `Create`, so anything
    # reading one and not the other misses half the fediverse — as our own ingest had to learn.
    |> Enums.maybe_put("audience", recipients[:audience])
  end

  @doc "Who an outgoing object is published as: `subject`, else the object's creator (or the activity's subject), with the actor type and locality loaded, which the interaction policy and canonical URLs need. Returns nil when there is none."
  def ap_outgoing_subject(subject, object) do
    (subject ||
       e(object, :created, :creator, nil) ||
       e(object, :created, :creator_id, nil) || e(object, :activity, :subject, nil) ||
       e(object, :activity, :subject_id, nil))
    |> repo().maybe_preload([:shared_user, character: [:peered]], prune: true)
  end

  @doc """
  Builds the params an outgoing object type hands to `ActivityPub.create/1` or `ActivityPub.update/1`, through the steps every post-like type repeats: recipients (`determine_recipients/4`), the `Note` content (`Bonfire.Social.PostContents.ap_prepare_object_note/7`), media (`Bonfire.Files.ap_merge_media/3`), the interaction policy (`ap_prepare_outgoing_interaction_policy/3`) and addressing (`put_addressing/2`).

  What is specific to the type goes in `type_fun`, called as `type_fun.(note, context)` once the content and media are in, and returning `{object, extra_params}`: the AP object reshaped (its own type and fields, its `id`) and a map of further params to merge in (eg. `published`, `context`). `context` is `%{actor: ..., context: ..., reply_to: ..., recipients: ...}`. The interaction policy is merged into the object after `type_fun`, and the addressing is put last.

  `subject` is the Bonfire character the object is published by, and `object` has to be preloaded as the steps above need it (`:post_content`, `:media`, `:replied`...). Returns `{:ok, params}`, or the error of looking up the actor.

  Options:

    * `:actor` — the `ActivityPub.Actor` of `subject`, when the caller already has it (looked up otherwise)
    * `:content_subject` — what the content and the interaction policy are prepared for in place of `subject` (default `subject`)
    * `:recipients_opts` — options for `determine_recipients/4` (`:cc`, `:verb`)

  Lives here, rather than in a module of its own, since it only composes functions of this module and its siblings' callers already reach for it.
  """
  def ap_build_outgoing_object(subject, verb, object, type_fun, opts \\ [])
      when is_function(type_fun, 2) do
    is_public = Bonfire.Boundaries.object_public?(object)

    %{mentions: mentions} =
      recipients = determine_recipients(subject, object, is_public, opts[:recipients_opts] || [])

    content_subject = opts[:content_subject] || subject

    interaction_policy =
      ap_prepare_outgoing_interaction_policy(content_subject, object,
        mentioned_characters: recipients[:mentioned_characters]
      )

    with {:ok, actor} <-
           if(opts[:actor],
             do: {:ok, opts[:actor]},
             else: ActivityPub.Actor.get_cached(pointer: subject)
           ),
         # TODO: add a followers-only preset?
         {context, reply_to} <- Bonfire.Social.Threads.ap_prepare_context_and_reply_to(object) do
      note =
        Bonfire.Social.PostContents.ap_prepare_object_note(
          content_subject,
          verb,
          object,
          actor,
          mentions,
          context,
          reply_to
        )
        |> then(
          &maybe_apply(
            Bonfire.Files,
            :ap_merge_media,
            [&1, e(object, :media, nil), [audience: recipients[:audience]]],
            fallback_return: &1
          )
        )

      {typed_object, extra_params} =
        type_fun.(note, %{
          actor: actor,
          context: context,
          reply_to: reply_to,
          recipients: recipients
        })

      # to/cc/bcc/audience, on the activity and the object, in one place
      {:ok,
       %{
         pointer: uid!(object),
         local: true,
         actor: actor,
         object: Map.merge(typed_object, interaction_policy)
       }
       |> Map.merge(extra_params)
       |> put_addressing(recipients)}
    end
  end

  # FEP-1b12 marks belonging with `audience` naming the group, which is what every threadiverse implementation reads to decide a post is a group's. Derived from the same place a reply's group comes from, so "which group is this in" has one answer across incoming and outgoing.
  # Returns a bare ap_id or nil, NOT a list. Lemmy types `audience` as `Option<ObjectId<ApubCommunity>>` on both its `Note` and `Page`, and unlike `to`/`cc` it has no `deserialize_one_or_many`, so an array is rejected outright: a live post into a real community answered `400 data did not match any variant of untagged enum AnnouncableActivities` until this was scalar.
  # Every capture we hold sends a bare string too.
  # Public for activities ABOUT an object in a group as well (a `Lock` names the group whose moderator closed the thread), so "which group is this in" has the one answer.
  # A group hosted elsewhere is addressed (and named as the audience) only by a post whose boundary suits it: a public post in a public group, a non-public one in a group that isn't. PieFed re-announces any `Create` addressed to one of its communities as Public to all its followers, whatever the post's own `to` (`pyfedi/app/activitypub/routes.py:1895-1922`), and Lemmy refuses a non-public post in a public community and a public one in a private community (`verify_visibility`). So a followers-only or mentions-only post in a public community's thread goes to whom it names, not to the community. A group we host is addressed as before: it relays only public posts itself.
  # TODO before Lemmy 1.0 ships: Lemmy 1.0 reads `manuallyApprovesFollowers: true` as a Private community and refuses any content with Public in `to`/`cc`, addressing its own as `[community, community/followers]`. We mirror such a community as `on_request` with `global` visibility, so a member's public post is refused and a non-public one is never sent to it (`group_remote_posting_test.exs`, "a Private Lemmy community"). Our own `on_request` groups also declare `manuallyApprovesFollowers: true` though following them isn't reviewed, so Lemmy 1.0 would read them as private too. Fix both sides: declare it from whether following needs approval, and mirror a group that declares it without an `openness` of its own as non-public, addressed to the community and its followers
  defp audience_suits?(object, is_public?) do
    case group_actor_of(object) do
      {:ok, %{local: false, pointer_id: group_id}} when is_binary(group_id) ->
        remote_group_public?(group_id) == is_public?

      _ ->
        true
    end
  end

  # what the mirror holds of the group's visibility, as its origin declares it (`Categories.create_remote/2`)
  defp remote_group_public?(group_id) do
    with {:ok, group} <- get_character_by_id(group_id) do
      group
      |> Bonfire.Boundaries.Presets.group_dimension_slugs()
      |> Map.get(:visibility)
      |> Bonfire.Boundaries.Presets.slug_scope() == "global"
    else
      # not found: as before
      _ -> true
    end
  end

  def maybe_determine_audience(object) do
    case group_actor_of(object) do
      {:ok, %{ap_id: ap_id}} when is_binary(ap_id) -> ap_id
      _ -> nil
    end
  end

  @doc """
  Where an activity about `object` would be announced: the group we host that it is in, and whether the object is public, as `announce_by_group/2` needs them. `nil` when the object is in no group we host.

  A group announces an activity when it wraps it in its own `Announce` and sends that to its followers. They hear of what happens in it through the group, not through whoever acted: a moderator closing a thread, an author editing or deleting their post. Lemmy announces every activity in a community it hosts this way (`send_activity_in_community`). Not for a `Create`, which the group's auto-boost already announces, and never for a group we only mirror, which would be announcing on its origin's behalf.

  Found apart from announcing so a caller can look BEFORE the activity is applied, which can take the object away (a deletion) and with it the way to find its group, and announce only once the activity has been accepted. `Outgoing` and `Incoming` do this for whichever type of object, from `group_announce_target_of_activity/1`, or from this function when the object is about to go.
  """
  def group_announce_target(object) do
    with {:ok, %{local: true} = group_actor} <- group_actor_of(object) do
      # a like is addressed to the post's author and the group rather than Public, so the announce's own check would refuse it: announced when the POST is public, as the threadiverse relays upvotes
      %{group: group_actor, public?: object_ap_public?(object)}
    else
      _ -> nil
    end
  end

  # The activities a group announces to its followers when they are about something in it, as Lemmy's communities do for every announcable activity (`send_activity_in_community`): an edit or a deletion of a post, a like (the threadiverse's upvote), a lock, a ban from the group, and the `Undo` of the last three. Not a `Create`, which the group's auto-boost announces, and so not a poll vote either, which is addressed to the poll's author alone: the poll's updated counts are what followers get.
  @announced_by_group ["Update", "Delete", "Like", "Lock", "Block"]
  @announced_by_group_when_undone ["Like", "Lock", "Block"]

  @doc """
  Where the group an `activity` is about would announce it, or `nil` when it is not one a group announces, or it is about nothing in a group we host.

  Read from the AP activity alone, so the same answer comes whichever way it went: what the activity names as its `target` (a ban names the group), else its `object` (a post; for an `Undo`, the activity it undoes and so what that one is about). Works for any type of object, so no type's module has to know about it.

  Called BEFORE the activity is applied by whatever receives it: a deletion takes the object, and with it the way to find its group.
  """
  def group_announce_target_of_activity(%{data: %{} = data}) do
    with {about, subject} when not is_nil(subject) <- announce_subject(data),
         pointer_id when is_binary(pointer_id) <-
           subject |> ActivityPub.Object.get_ap_id() |> get_pointer_id_by_ap_id(),
         {:ok, %{} = thing} <- Bonfire.Common.Needles.get(pointer_id, skip_boundary_check: true),
         # only a ban names the group as what it is about; anything else about the group itself (its own deletion) is not announced through it
         true <- about == :target or not group?(thing) do
      group_announce_target(thing)
    else
      _ -> nil
    end
  end

  def group_announce_target_of_activity(_), do: nil

  defp group?(%{__struct__: Bonfire.Classify.Category, type: :group}), do: true
  defp group?(_), do: false

  defp announce_subject(%{"type" => type} = data) when type in @announced_by_group,
    do: named_by(data)

  defp announce_subject(%{"type" => "Undo", "object" => undone}) do
    undone_data =
      case undone do
        %{} = data -> data
        ap_id -> e(ActivityPub.Object.get_cached!(ap_id: ap_id), :data, nil)
      end

    if e(undone_data, "type", nil) in @announced_by_group_when_undone,
      do: named_by(undone_data)
  end

  defp announce_subject(_), do: nil

  defp named_by(%{"target" => target}) when not is_nil(target), do: {:target, target}
  defp named_by(%{"object" => object}), do: {:object, object}
  defp named_by(_), do: nil

  @doc "The group found by `group_announce_target/1` announces `activity` to its followers. Nothing for `nil`."
  def announce_by_group(nil, _activity), do: nil

  def announce_by_group(%{group: group_actor, public?: public?}, activity) do
    with {:error, e} <-
           ActivityPub.announce(%{actor: group_actor, object: activity},
             skip_public_check: public?
           ) do
      warn(e, "the group could not announce the activity to its followers")
    end
  end

  @doc """
  The AP ids of the remote followers of the group an object is in, who may see it. `[]` when the object is in no group, or in one hosted elsewhere (that instance announces to its own followers).

  A server that follows the group and not the author knows a post only through the group's `Announce`. Mastodon deletes a status only on a `Delete` from the account that wrote it, so the author's `Delete` has to be delivered to those servers as well, as a recipient that is not shown (`bcc`).
  """
  def maybe_object_group_followers_ap_ids(object) do
    with {:ok, _object, %{} = group} <-
           maybe_apply(Bonfire.Classify.Categories, :group_of_object, [object],
             fallback_return: nil
           ),
         {:ok, %{local: true}} <- ActivityPub.Actor.get_cached(pointer: group),
         {:ok, actors} <- external_recipients_for_object(group, object) do
      Enum.map(actors, & &1.ap_id)
    else
      _ -> []
    end
  end

  # Adds the remote followers of the group `object` is in to the `bcc` of `recipients` (as `maybe_object_group_followers_ap_ids/1` lists them), so an activity about the object reaches them directly as well as through the group's own `Announce` of it. Unchanged when the object is in no group, or in one hosted elsewhere.
  # For an activity a server only accepts from the account that wrote the object, which a copy relayed by the group is not (ours is normalised, and unsigned): Mastodon applies an `Update` and a `Delete` only that way. Not shown as a recipient (`bcc`).
  defp maybe_put_group_followers_bcc(recipients, object) do
    followers = maybe_object_group_followers_ap_ids(object)

    Map.update(recipients, :bcc, followers, &Enum.uniq(List.wrap(&1) ++ followers))
  end

  # The same for who `object` quotes and who quotes it, or asked to: their server has it because of that
  defp maybe_put_quote_participants_bcc(recipients, object) do
    participants =
      maybe_apply(Bonfire.Social.Quotes, :quote_participants_ap_ids, [object],
        fallback_return: []
      )

    Map.update(recipients, :bcc, participants, &Enum.uniq(List.wrap(&1) ++ participants))
  end

  # judged the way `ActivityPub.announce/2` judges what it announces, so "public" means the same on both sides
  defp object_ap_public?(object) do
    case ActivityPub.Object.get_cached(pointer: object) do
      {:ok, %{data: data}} -> ActivityPub.Utils.public?(data)
      _ -> false
    end
  end

  @doc """
  Publishes a moderator REMOVING an object from the group it was posted in: a `Delete` of it by the moderator, with the reason as `summary` (`Bonfire.Social.Moderations.summary/2`, which falls back to `hide`'s default when none is given) and the group as `audience`, relayed by the group.

  The threadiverse's mod "remove", which Lemmy applies as taking the post out of the community. The object is NOT deleted here (`keep_object: true`): it was removed from the group, and stays on its author's profile.
  """
  def publish_moderator_delete(moderator, object, reason \\ nil, opts \\ []) do
    with {:ok, %{ap_id: moderator_ap_id}} <- ActivityPub.Actor.get_cached(pointer: moderator),
         {:ok, ap_object} <- ActivityPub.Object.get_cached(pointer: object),
         {:ok, activity} <-
           ActivityPub.delete(ap_object, true,
             keep_object: true,
             subject: moderator_ap_id,
             # `hide`: the moderation log's verb for taking a post out of a group
             summary: Bonfire.Social.Moderations.summary(reason, :hide),
             audience: maybe_determine_audience(object),
             # its moderation record, so the group's echo of it is known as ours and finds it
             pointer: opts[:pointer]
           ) do
      # the object is kept, so the group is still found from the activity alone
      activity
      |> group_announce_target_of_activity()
      |> announce_by_group(activity)

      {:ok, activity}
    end
  end

  # an activity about the group itself, such as a ban from it, is relayed by that group
  defp group_actor_of(%{__struct__: Bonfire.Classify.Category, type: :group} = group),
    do: ActivityPub.Actor.get_cached(pointer: group)

  defp group_actor_of(object) do
    case maybe_apply(Bonfire.Classify.Categories, :group_of_object, [object],
           fallback_return: nil
         ) do
      {:ok, _object, %{} = group} -> ActivityPub.Actor.get_cached(pointer: group)
      _ -> nil
    end
  end

  defp boundary_granted_recipients(subject, object) do
    case external_recipients_for_object(subject, object) do
      {:ok, actors} -> Enum.map(actors, & &1.ap_id)
      _ -> []
    end
    |> debug("boundary-granted recipients to bcc")
  end

  @doc """
  Remote actors who should receive `object`, according to boundaries.

  Takes a character and an object pointer rather than AP activity data, so it can also be called while PREPARING an activity for publication, before any AP object exists for it. `external_followers_for_activity/3` is the delivery-time wrapper that resolves an AP activity to its pointer and delegates here.

  Candidates are the author's remote followers, narrowed to those actually granted `:see` and `:read`. Grantees who do not follow the author are deliberately NOT included: delivery stays gated on mentioned-or-following.

  Options:

    * `:exclude_ids` — pointer ids already addressed elsewhere, skipped to avoid redundant delivery
  """
  def external_recipients_for_object(character, object, opts \\ []) do
    exclude_ids = opts[:exclude_ids] || []

    with federation_mode when is_atom(federation_mode) and not is_nil(federation_mode) <-
           Bonfire.Federate.ActivityPub.federation_mode(character)
           |> info("external_recipients_for_object:federation_mode"),
         # preload `subject.character.peered` so the `is_local?` reject below classifies each follower's locality without an on-demand (raising) preload
         followers when is_list(followers) and followers != [] <-
           get_followers(character, :activity, :subject_character_peered,
             exclude_ids: exclude_ids
           )
           |> debug("got_followers (excluding already addressed)")
           |> Enum.reject(&is_local?/1)
           |> debug("remote followers"),
         granted_followers when is_list(granted_followers) and granted_followers != [] <-
           Bonfire.Boundaries.permitted_users(followers, [:see, :read], object) do
      {:ok,
       granted_followers
       |> Enum.map(&uid/1)
       # Skip granted followers already in addressed recipients
       |> Enum.reject(&(&1 in exclude_ids))
       |> debug("granted followers (excluding already addressed)")
       |> ActivityPub.Actor.list_cached()
       |> Bonfire.Federate.ActivityPub.filter_federation_allowed(
         current_user: character,
         federation_mode: federation_mode
       )}
    else
      [] ->
        debug(character, "No remote followers or grants")
        {:ok, []}

      e ->
        warn(e, "Could not determine boundary-based recipients")
        {:ok, []}
    end
    |> debug("recipients based on grants")
  end

  # def determine_recipients(_actor, _comment, to, cc) do
  #   # this doesn't feel very robust
  #   # to =
  #   #   unless is_nil(get_in_reply_to(comment)) do
  #   #     # FIXME: replace with correct call
  #   #     participants =
  #   #       Threads.list_comments_in_thread(comment.thread)
  #   #       |> Enum.map(fn comment -> comment.creator_id end)
  #   #       |> Enum.map(&ActivityPub.Actor.get_cached!(pointer: &1))
  #   #       |> Enum.filter(fn actor -> actor end)
  #   #       |> Enum.map(fn actor -> actor.ap_id end)

  #   #     (participants ++ to)
  #   #     |> Enum.dedup()
  #   #     |> List.delete(Map.get(Actor.get_cached!(pointer: actor.id), :ap_id))
  #   #   else
  #   #     to
  #   #   end

  #   {to, cc}
  # end

  # TODO: unused, delete once confirmed (no callers; outgoing replies get their `inReplyTo` from `Bonfire.Social.Threads.ap_prepare_context_and_reply_to/1`, which handles pruned AP rows)
  # def get_in_reply_to(comment) do
  #   reply_to_id = Map.get(comment, :reply_to_id)
  #
  #   if reply_to_id do
  #     case ActivityPub.Object.get_cached!(pointer: reply_to_id) do
  #       nil ->
  #         nil
  #
  #       object ->
  #         object.data["id"]
  #     end
  #   else
  #     nil
  #   end
  # end

  @doc """
  The ActivityPub id of a Bonfire object or character, even once the AP lib's row for a remote one was pruned (`ActivityPub.Pruner`).

  Tries, in order: its row in the AP lib (`pointer_id`), its loaded `peered` canonical URI (a remote object's AP id, which Bonfire keeps), its AP actor (only for a character: a local one has no row until it federates), then its `Peered` row looked up. Pass it loaded, with `peered` preloaded where the caller has it: then a pruned remote object costs no more queries than a held one.

  Returns the id, or `{:error, _}` when there is none (eg. a local post that never federated). Limitations: a remote object whose AP id differs from its canonical URI (none known) gets the URI. Only what is loaded and present counts as known (a loaded `Character`, a loaded `Peered`): a `nil` or missing field can come from a struct that was never preloaded, so when the AP row misses, whether it is a character and its `Peered` URI are each looked up (an `exists?` query and a `Peered` query), unless loaded.
  """
  def get_object_ap_id(%{id: id} = object) when is_binary(id) do
    with nil <- ap_row_id(ActivityPub.Object.get_cached!(pointer: id)),
         nil <- loaded_canonical_uri(object),
         nil <- if(character?(object), do: ap_row_id(ActivityPub.Actor.get_cached!(pointer: id))),
         nil <- looked_up_canonical_uri(object) do
      error(id, "No AP id found for this object")
    end
  end

  def get_object_ap_id(_) do
    {:error, "No valid object provided to get_object_ap_id/1"}
  end

  defp ap_row_id(%{ap_id: ap_id}) when is_binary(ap_id), do: ap_id
  defp ap_row_id(%{data: %{"id" => ap_id}}) when is_binary(ap_id), do: ap_id
  defp ap_row_id(_), do: nil

  defp loaded_canonical_uri(%{peered: %{canonical_uri: uri}}) when is_binary(uri), do: uri
  defp loaded_canonical_uri(_), do: nil

  # a loaded `Character` says so; anything else (a `character` key is stitched onto many schemas, and nil may mean not preloaded) is checked in the database
  defp character?(%Bonfire.Data.Identity.Character{}), do: true
  defp character?(%{character: %Bonfire.Data.Identity.Character{}}), do: true
  defp character?(%{id: id}), do: character_row?(id)

  defp character_row?(id) do
    require Ecto.Query

    Ecto.Query.from(c in Bonfire.Data.Identity.Character, where: c.id == ^id)
    |> repo().exists?()
  end

  # a loaded `Peered` was already read by `loaded_canonical_uri/1`; anything else (nil may mean not preloaded) is looked up
  defp looked_up_canonical_uri(%{peered: %Bonfire.Data.ActivityPub.Peered{}}), do: nil
  defp looked_up_canonical_uri(%{id: id}), do: peered_uri(id)

  defp peered_uri(id) do
    case Bonfire.Federate.ActivityPub.Peered.get_by_uid(id) do
      {:ok, %{canonical_uri: uri}} when is_binary(uri) -> uri
      _ -> nil
    end
  end

  def get_object_ap_id!(object) do
    with {:error, e} <- get_object_ap_id(object) do
      log("AP - get_object_ap_id!/1 - #{e}")
      nil
    end
  end

  @doc """
  Finds the id of the Bonfire object that an ActivityPub object stands for, from the AP object struct or its URI, even if the AP object has been pruned from the cache. Returns `nil` when there is none.

  Tries, in order:
  - the `pointer` field
  - the `pointer_id` field
  - the `id` of a struct that is not itself an AP object (a Bonfire one)
  - `data["id"]`, through the `Peered` lookup of its URI
  - a bare URI, through the same lookup

  ## Examples

  When a `Peered` record exists for the URI (these need that record, so they are not run as doctests):

      pointer_id_from_ap_object("https://remote.example/objects/123")
      # => "01FXYZ123ABC"

      pointer_id_from_ap_object(%{data: %{"id" => "https://remote.example/objects/123"}})
      # => "01FXYZ123ABC"

      iex> pointer_id_from_ap_object(%{pointer_id: "01FXYZ123ABC"})
      "01FXYZ123ABC"

      iex> pointer_id_from_ap_object(%{})
      nil
  """
  def pointer_id_from_ap_object(%{pointer: %{id: pointer_id}}) when is_binary(pointer_id),
    do: pointer_id

  def pointer_id_from_ap_object(%{pointer_id: pointer_id}) when is_binary(pointer_id),
    do: pointer_id

  def pointer_id_from_ap_object(%struct{id: id})
      when struct not in [ActivityPub.Actor, ActivityPub.Object],
      do: id

  def pointer_id_from_ap_object(%{data: %{"id" => uri}}) when is_binary(uri),
    do: pointer_id_from_peered(Bonfire.Federate.ActivityPub.Peered.get_by_uri(uri))

  def pointer_id_from_ap_object(uri) when is_binary(uri),
    do: pointer_id_from_peered(Bonfire.Federate.ActivityPub.Peered.get(uri))

  def pointer_id_from_ap_object(o) do
    error(o, "Unrecognized AP object format for extracting pointer_id")
    nil
  end

  # `Peered.get/1` gives an `{:error, :not_found}` for an unknown URI, which is no id
  defp pointer_id_from_peered(%{id: id}) when is_binary(id), do: id
  defp pointer_id_from_peered({:ok, %{id: id}}) when is_binary(id), do: id
  defp pointer_id_from_peered(_), do: nil

  @doc """
  The AP object of a Bonfire object (a struct or an id) for federating an activity about it, found among the AP lib's rows or else, when `ActivityPub.Pruner` deleted the row of a remote object we still hold, fetched again from its AP id (kept as the `Peered` canonical URI).

  Limitations: the refetch is a network request to the object's origin, so it fails (as `{:error, :not_found}`) when that is gone or unreachable, and nothing is federated then; a local object that never federated has no AP id, so is not found either.
  """
  def ap_object_for_federation(object) do
    with {:error, :not_found} <- Object.get_cached(pointer: object) do
      refetch_pruned_ap_object(object)
    end
  end

  defp refetch_pruned_ap_object(object) do
    with %{id: id} = loaded when is_binary(id) <- load_with_peered(object),
         ap_id when is_binary(ap_id) <-
           get_object_ap_id(loaded),
         {:ok, %{data: %{"id" => _}} = ap_object} <-
           ActivityPub.Federator.Fetcher.fetch_object_from_id(ap_id) do
      {:ok, ap_object}
    else
      other ->
        debug(other, "found no AP object, held or refetched, for #{inspect(Enums.id(object))}")
        {:error, :not_found}
    end
  end

  defp load_with_peered(%{id: _} = object), do: repo().maybe_preload(object, :peered)

  defp load_with_peered(id) when is_binary(id) do
    case Bonfire.Common.Needles.get(id, skip_boundary_check: true) do
      {:ok, object} -> load_with_peered(object)
      _ -> nil
    end
  end

  defp load_with_peered(_), do: nil

  @doc """
  The liked or boosted object an incoming `Undo` names by its AP id: from the AP lib's row, else (once `ActivityPub.Pruner` deleted it) through the `Peered` row of our own copy.

  Limitations: `verb` is only used for the boundary check on the AP-row path, the `Peered` path loads without one (an `Undo` only takes back an edge that exists); returns `{:error, :not_found}` for an object we hold no copy of.
  """
  def undone_pointable(user, ap_id, verb) do
    pointable_opts = [current_user: user, verbs: [verb]]

    with {:ok, object} <- Object.get_cached(ap_id: ap_id) do
      return_pointable(object, pointable_opts)
    else
      _ ->
        with id when is_binary(id) <-
               pointer_id_from_ap_object(ap_id) do
          Bonfire.Common.Needles.get(id, skip_boundary_check: true)
        else
          _ -> {:error, :not_found}
        end
    end
  end

  @doc """
  A placeholder for a remote object we know of by its URL but couldn't fetch, so the replies to it can be threaded under its id rather than each start a thread of their own: a plain pointer (of the generic `APActivity` type, the real one not being known), soft-deleted like a deleted reply so nothing lists it, and found by its URL through `Peered`. The object takes its place under the same id when it arrives (`Incoming`).

  `Peered` is what tells it from a deleted object, which loses its `Peered` (`Bonfire.Social.Objects.delete/2`). Nothing is made for a local URL: we hold all of ours.
  """
  def get_or_create_placeholder(url, opener_id \\ nil)

  def get_or_create_placeholder(url, opener_id) when is_binary(url) do
    cond do
      String.starts_with?(url, Bonfire.Common.URIs.base_url()) -> nil
      id = placeholder_id(url) -> {:ok, id}
      true -> create_placeholder(url, opener_id)
    end
  end

  def get_or_create_placeholder(_, _), do: nil

  @doc """
  The local id of the post that opens the thread an incoming object's `context` names, if we hold it: as the context's collection gave it when it was fetched for this object (`ActivityPub.Federator.Fetcher.context_opener/1`), or the context itself when it is a post, as with Lemmy.

  Limitations: an opener whose AP row was pruned is found only if we hold it with a `Peered` canonical URI (`pointer_id_from_ap_object/1`); nil otherwise.
  """
  def thread_opener_id(%{"context" => context}) when is_binary(context) do
    with ap_id when is_binary(ap_id) <-
           ActivityPub.Federator.Fetcher.context_opener(context) || context,
         pointer_id when is_binary(pointer_id) <-
           (case Object.get_cached(ap_id: ap_id) do
              {:ok, object} -> pointer_id_from_ap_object(object)
              _ -> pointer_id_from_ap_object(ap_id)
            end) do
      pointer_id
    else
      _ -> nil
    end
  end

  def thread_opener_id(_), do: nil

  @doc "The id of the placeholder for `url` (see `get_or_create_placeholder/1`), if there is one."
  def placeholder_id(url) when is_binary(url) do
    import Ecto.Query

    from(p in Pointer,
      join: peered in assoc(p, :peered),
      where: peered.canonical_uri == ^url and not is_nil(p.deleted_at),
      select: p.id
    )
    |> repo().one()
  end

  def placeholder_id(_), do: nil

  defp create_placeholder(url, opener_id) do
    import Ecto.Query
    id = Needle.UID.generate(Pointer)

    with {:ok, _} <- Pointer.create(id, Bonfire.Data.Social.APActivity) |> repo().insert(),
         {1, _} <-
           from(p in Pointer, where: p.id == ^id)
           |> repo().update_all(set: [deleted_at: DateTime.utc_now()]),
         {:ok, _} <- Bonfire.Federate.ActivityPub.Peered.save_canonical_uri(id, url) do
      # replies to it received at once each make one, and the first to record the URL is the one
      id = placeholder_id(url) || id
      Utils.maybe_apply(Bonfire.Social.Threads, :place_placeholder, [id, opener_id])
      {:ok, id}
    else
      e ->
        error(e, "Could not make a placeholder for #{url}")
        nil
    end
  end

  @doc """
  The Bonfire id of what an AP id stands for: an object, a local actor, or an object whose AP row was pruned (found through `pointer_id_from_ap_object/1`). Returns `nil` when there is none.

  Limitations: a pruned object is found only if Bonfire holds it with a `Peered` canonical URI.
  """
  def get_pointer_id_by_ap_id(ap_id) when is_binary(ap_id) do
    case ActivityPub.Object.get_cached(ap_id: ap_id) do
      {:ok, %{pointer_id: pointer_id}} when is_binary(pointer_id) ->
        pointer_id

      _ ->
        # might be a local actor
        case ActivityPub.Actor.get_cached(ap_id: ap_id) do
          {:ok, %{pointer_id: pointer_id}} when is_binary(pointer_id) ->
            pointer_id

          _ ->
            case pointer_id_from_ap_object(ap_id) do
              id when is_binary(id) -> id
              _ -> nil
            end
        end
    end
  end

  def get_pointer_id_by_ap_id(_), do: nil

  def create_author_object(%{author: nil}) do
    nil
  end

  def create_author_object(%{author: author}) do
    uri = URI.parse(author)

    if uri.host do
      %{"url" => author, "type" => "Person"}
    else
      %{"name" => author, "type" => "Person"}
    end
  end

  @doc """
  Returns the web page URL of an AP object from its `url`, which can be a string, a Link, or a list of either. Prefers a Link with `mediaType` `text/html`, then the first URL.

      iex> Bonfire.Federate.ActivityPub.AdapterUtils.ap_object_web_url(%{"url" => [%{"href" => "https://a.local/x.mp4", "mediaType" => "video/mp4"}, %{"href" => "https://a.local/x", "mediaType" => "text/html"}]})
      "https://a.local/x"

      iex> Bonfire.Federate.ActivityPub.AdapterUtils.ap_object_web_url(%{"id" => "https://a.local/objects/1"})
      nil
  """
  def ap_object_web_url(%{"url" => url}), do: do_ap_object_web_url(url)
  def ap_object_web_url(_), do: nil

  defp do_ap_object_web_url(url) when is_binary(url), do: url
  defp do_ap_object_web_url(%{"href" => href}) when is_binary(href), do: href

  defp do_ap_object_web_url(urls) when is_list(urls) do
    Enum.find_value(urls, fn
      %{"href" => href, "mediaType" => "text/html"} when is_binary(href) -> href
      _ -> nil
    end) || Enum.find_value(urls, &do_ap_object_web_url/1)
  end

  defp do_ap_object_web_url(_), do: nil

  def get_author(nil), do: nil

  def get_author(%{"url" => url}), do: url

  def get_author(%{"name" => name}), do: name

  def get_author(author) when is_binary(author), do: author

  def maybe_create_banner_object(nil, _actor), do: nil

  def maybe_create_banner_object(url, actor) do
    maybe_upload(Bonfire.Files.ImageUploader, url, actor)
  end

  def maybe_create_image_object(nil, _actor), do: nil

  def maybe_create_image_object(url, actor) do
    maybe_upload(Bonfire.Files.BannerUploader, url, actor)
  end

  def maybe_format_image_object_from_path("http" <> _ = url) do
    %{
      "type" => "Image",
      "url" => url
    }
  end

  def maybe_format_image_object_from_path(path) when is_binary(path) do
    %{
      "type" => "Image",
      "url" => Bonfire.Federate.ActivityPub.Adapter.base_url() <> path
    }
  end

  def maybe_format_image_object_from_path(_), do: nil

  def maybe_attach_property_value(key, "http" <> _ = url)
      when is_binary(url),
      do: property_value(key || l("Website"), "<a rel=\"me\" href=\"#{url}\">#{url}</a>")

  def maybe_attach_property_value(:website, url) when is_binary(url),
    do: maybe_attach_property_value(nil, "http://" <> url)

  def maybe_attach_property_value(key, value) when is_binary(value),
    do: property_value(to_string(key), value)

  def maybe_attach_property_value(_, _), do: nil

  defp property_value(name, value) do
    %{
      "name" => name,
      "type" => "PropertyValue",
      "value" => value
    }
  end

  def maybe_create_icon_object(nil, _actor), do: nil

  def maybe_create_icon_object(url, actor) do
    maybe_upload(Bonfire.Files.IconUploader, url, actor)
  end

  defp maybe_upload(adapter, url, %{} = actor) do
    debug(url)

    with files when not is_nil(files) <- maybe_module(Bonfire.Files),
         {:ok, %{id: id}} <-
           files.save_url_as_media(
             actor,
             url,
             %{},
             adapter || Bonfire.Files.ImageUploader
           ) do
      id
    else
      _ ->
        nil
    end
  end

  def get_or_create_service_character(
        service_character_id \\ service_character_id(),
        service_character_username \\ service_character_username()
      ) do
    maybe_apply(Bonfire.Me.Users, :get_or_create_service_character, [
      service_character_id,
      service_character_username,
      service_character_bio(),
      service_character_name()
    ])
  end

  # Set when the bot is made, so only a bot made from now on has them. The handle (`service_character_username/0`) is the same for every instance by default, so the display name is what says whose bot it is.
  def service_character_name, do: "#{service_character_host()} bot"

  # The host alone, with no port: a port is no part of a name, and the bot is made by a migration, which runs before the web endpoint has started and so does not know the port.
  defp service_character_host do
    case Bonfire.Common.URIs.base_uri() do
      %URI{host: host} when is_binary(host) -> host
      _ -> Bonfire.Common.URIs.base_domain()
    end
  end

  # TODO: moderators should be able to post as, message from, and reply to DMs as this bot, so that a person who writes to it sees one account answer and does not learn who the moderators are

  # Plain English and not `l/1`: it is stored once, in the language of whoever's request made the bot
  def service_character_bio,
    do:
      "The federation bot of the #{service_character_host()} instance. You can send it a message or mention it in a post to reach the moderators of this instance."

  def incoming_boundary_circles(activity, object, is_public? \\ nil) do
    is_public? =
      case is_public? do
        nil -> is_public?(activity, object)
        _ -> is_public?
      end
      |> debug("is_public??")

    object = e(object, :data, nil) || object

    all_known_recipient_characters(activity, object)
    |> recipients_boundary_circles(activity, is_public?, object["interactionPolicy"], object)
  end

  @doc "The boundary and `to_circles` for an incoming object: its recipients, plus its `interactionPolicy` as per-verb grants and denials (`{circle, verbs: [verb: true | false]}`, see `ap_incoming_interaction_policy_to_verb_grants/2`). Pass the `object` when it isn't embedded in the activity, so its own addressing counts too (eg. Friendica addresses only the object to the author's followers)."
  def recipients_boundary_circles(
        recipients,
        activity,
        is_public?,
        interaction_policy \\ [],
        object \\ nil
      ) do
    policy_circles = ap_incoming_interaction_policy_to_verb_grants(activity, interaction_policy)

    if is_public? do
      # For public content, DON'T populate to_circles with recipients
      # The "public_remote" → "public" preset already grants appropriate access
      {"public_remote", policy_circles}
    else
      # For private/direct content, keep recipient-specific grants
      is_local? = e(activity, :local, nil)

      to_circles =
        Enum.map(recipients || [], fn {_, character} ->
          if is_local? || Bonfire.Federate.ActivityPub.federating?(character), do: id(character)
        end)

      {"custom",
       to_circles ++
         addressed_author_followers_circle_ids(activity, object) ++
         Enum.map(
           moderators_if_service_character(Enum.map(recipients || [], &elem(&1, 1))),
           &id/1
         ) ++
         policy_circles}
    end
  end

  @doc "Whether an incoming object names the public collection only in `cc` (or `bto`/`bcc`), never in `to`: what Mastodon sends for an \"unlisted\" post, readable by anyone but kept out of public timelines."
  def public_in_cc_only?(activity, object) do
    data =
      [e(object, :data, nil) || object, e(activity, :data, nil) || activity]
      |> Enum.filter(&is_map/1)

    Enum.any?(data, &ActivityPub.Utils.has_as_public?([&1["cc"], &1["bto"], &1["bcc"]])) and
      not Enum.any?(data, &ActivityPub.Utils.has_as_public?(&1["to"]))
  end

  @doc "Whether one of the instance's bots (the current one or an earlier one, see `service_character_ids/0`) is among `recipients` (characters or ids; anything else, such as a `{circle, verbs: …}` entry, is skipped)."
  def service_character_among?(recipients) do
    bot_ids = service_character_ids()

    recipients
    |> List.wrap()
    |> Enum.reject(&is_tuple/1)
    |> Enum.any?(&(id(&1) in bot_ids))
  end

  @doc """
  The users who can moderate the instance (everyone who holds `:mediate` for it, admins included, as for reports: `Bonfire.Me.Users.list_instance_wide/2`, with their character loaded) when the instance's federation bot is among `recipients` (characters or ids), else `[]`.

  A message to the bot is for the people behind it. They are named as recipients, as users: addressing the staff circles would let them read it but notify nobody (only user ids in `to_circles` are notified). Not to be added to the message's tags where the sender could see them.
  """
  def moderators_if_service_character(recipients) do
    if service_character_among?(recipients),
      do:
        maybe_apply(Bonfire.Me.Users, :list_instance_wide, [:mediate, [preload: :internal]],
          fallback_return: []
        ),
      else: []
  end

  @doc """
  An incoming object's `interactionPolicy` as `to_circles` entries granting or denying single verbs, `{circle, verbs: [verb: true | false]}`, per policy key:

  1. key absent: nothing, the object's own boundary decides;
  2. `automaticApproval` lists a circle (Public, the author's followers, who the author follows): its verbs, and only those, for that circle;
  3. only the author listed, and nobody else under `manualApproval`: its verbs denied to local users (on a private object that includes its recipients, as the author asked);
  4. only the author listed, others under `manualApproval`: nothing, the defaults apply (quoting and following send requests, and other activities may be accepted or rejected by the remote author).

  What the object's boundary already gives, or already withholds, is dropped when it's cast (`Bonfire.Boundaries.Acls.prepare_cast/3`), so only what changes someone's permissions is kept.
  """
  def ap_incoming_interaction_policy_to_verb_grants(activity, interaction_policy)
      when is_map(interaction_policy) do
    actor = incoming_actor_data(activity)

    author_id = e(actor, "id", nil)

    # the policy's audiences we have a circle for
    circles_by_url = incoming_circles_by_url(actor)

    # an `interactionPolicy` key, and the verbs it's about
    policy_verbs =
      Config.get_ext(:bonfire_federate_activitypub, :interaction_policy_verbs, %{
        "canLike" => [:like],
        "canAnnounce" => [:boost],
        "canReply" => [:reply],
        "canQuote" => [:quote]
      })

    Enum.flat_map(interaction_policy, fn {policy_key, rule} ->
      verbs = Map.get(policy_verbs, policy_key, [])
      automatic = List.wrap(e(rule, "automaticApproval", []))
      manual = List.wrap(e(rule, "manualApproval", []))

      cond do
        verbs == [] ->
          []

        # 3. only the author, nobody else even with approval
        automatic == [author_id] and manual -- [author_id] == [] ->
          [{:local, verbs: Enum.map(verbs, &{&1, false})}]

        # 4. only the author, others may ask: the defaults apply
        automatic == [author_id] ->
          []

        # 2. approved for a circle
        true ->
          for url <- automatic,
              circle = circles_by_url[url],
              circle,
              do: {circle, verbs: verbs}
      end
    end)
    |> debug("interaction_policy verb_grants")
  end

  def ap_incoming_interaction_policy_to_verb_grants(_, interaction_policy) do
    debug(interaction_policy, "no valid interaction_policy")
    []
  end

  @doc "The actor data (a map) of an incoming activity's author: embedded in the activity, or from the cache by its id. `nil` if neither."
  def incoming_actor_data(activity) do
    case e(activity, "actor", nil) || e(activity, :data, "actor", nil) do
      actor when is_map(actor) ->
        actor

      actor when is_binary(actor) ->
        ActivityPub.Actor.get_cached!(ap_id: actor) |> e(:data, nil)

      _ ->
        nil
    end
  end

  @doc "The audience URLs of an incoming object we have a circle for, each to that circle: Public to `:local`, and the author's own followers and following collections to the `:followers` and `:followed` stereotypes (which `Bonfire.Boundaries.Circles.resolve_id/2` resolves to the author's own circle)."
  def incoming_circles_by_url(actor_data) do
    [
      {ActivityPub.Config.public_uri(), :local},
      {e(actor_data, "followers", nil), :followers},
      {e(actor_data, "following", nil), :followed}
    ]
    |> Map.new()
    |> Map.delete(nil)
  end

  @doc """
  The id of the author's own followers circle, in a list, when an incoming activity is addressed to the author's followers collection, else `[]`. A local user's follow of the author adds them to that circle, so it stands here for the collection.

  Only the author's own collection maps. Another actor's followers collection (eg. of someone the author replies to) is a list that only that actor's server holds, and we can't resolve it: our circle of that actor's followers holds only the followers we know of, and the author may not be allowed to address them. So those are left out, and only the local users named directly get the object.
  """
  def addressed_author_followers_circle_ids(activity, object \\ nil) do
    actor = incoming_actor_data(activity)

    with true <- addressed_to_author_followers?(activity, actor, object),
         {:ok, %{pointer_id: author_id}} when is_binary(author_id) <-
           ActivityPub.Actor.get_cached(ap_id: e(actor, "id", nil)),
         circle_id when is_binary(circle_id) <-
           Bonfire.Boundaries.Circles.resolve_id(:followers, author_id) do
      [circle_id]
    else
      _ -> []
    end
  end

  @doc "Whether an incoming activity is addressed to its author's own followers collection (as a followers-only post is, and a direct message never is). The collection is the one the author's actor states in its `followers`, whatever its URL. Pass the `object` when it isn't embedded in the activity, since some servers (eg. Friendica) address only the object to the author's followers."
  def addressed_to_author_followers?(activity, actor_data \\ nil, object \\ nil) do
    circles_by_url = incoming_circles_by_url(actor_data || incoming_actor_data(activity))

    (all_object_recipients(activity) ++
       if(object, do: all_object_recipients(object), else: []))
    |> Enum.any?(&(circles_by_url[&1] == :followers))
  end

  # replaced by `ap_incoming_interaction_policy_to_verb_grants/2`: roles are ladders, so a policy about one verb granted or denied several (an author-only `canLike` also blocked replies), and a grant included reading, opening a private object to people it wasn't sent to
  # def ap_incoming_interaction_policy_to_circle_roles(activity, interaction_policy)
  #     when is_map(interaction_policy) do
  #   verb_role_map = %{"canLike" => :react, "canAnnounce" => :share, "canReply" => :participate, "canQuote" => :critique}
  #   negative_role_map = %{"canLike" => :cannot_react_or_more, "canAnnounce" => :cannot_share_or_more, "canReply" => :cannot_participate_or_more, "canQuote" => :cannot_critique_or_more}
  #   (... the author, followers, following and public URLs as in `ap_incoming_interaction_policy_to_verb_grants/2`)
  #   Enum.flat_map(interaction_policy, fn
  #     {policy_verb, %{"automaticApproval" => urls}} ->
  #       role = Map.get(verb_role_map, policy_verb)
  #       negative_role = Map.get(negative_role_map, policy_verb)
  #       urls = List.wrap(urls)
  #       cond do
  #         urls == [author_id] and negative_role -> [{:local, negative_role}]
  #         role -> (each url's circle: public → :local, followers → :followers, following → :followed) as `[{circle, role}]`
  #         true -> []
  #       end
  #     _ -> []
  #   end)
  # end
  # def ap_incoming_interaction_policy_to_circle_roles(_, _interaction_policy), do: []

  @doc "The AP fields stating who may interact with an outgoing object: `interactionPolicy` (what Mastodon reads) and `commentsEnabled` (what the PeerTube family reads), both derived from the same boundary check so they cannot contradict each other. Returned as a map for the caller to merge into the object. Pass `mentioned_characters:` (from `determine_recipients/4`) so a verb its mentioned recipients may all do isn't stated author-only on an object the public can't reach."
  def ap_prepare_outgoing_interaction_policy(subject, object, opts \\ []) do
    circles_to_check =
      Bonfire.Boundaries.Circles.list_user_built_ins(subject,
        include_circles: opts[:include_circles] || [:activity_pub, :followers, :followed]
      )
      |> debug("circles to check")

    can_circles_request =
      Bonfire.Boundaries.filter_circles_who_can(circles_to_check, :request, object,
        return: :names
      )
      |> debug("can request")

    # the author's AP id: `actor_id:` when the caller already has it (eg. the `actor` of a client's C2S document), which spares loading what the subject's canonical URL needs
    actor_id = opts[:actor_id] || Bonfire.Common.URIs.canonical_url(subject)

    # can_request_urls = policy_circles_urls(subject, can_circles_request)
    can_request_urls = policy_circles_urls(actor_id, can_circles_request)

    include_verbs =
      opts[:include_verbs] ||
        [{:boost, "Announce"}, {:quote, "Quote"}, {:reply, "Reply"}, {:like, "Like"}]

    # actor_id = Bonfire.Common.URIs.canonical_url(subject)

    Enum.reduce(include_verbs, %{}, fn {verb_slug, policy_verb}, acc ->
      can_circles =
        Bonfire.Boundaries.filter_circles_who_can(circles_to_check, verb_slug, object,
          return: :names
        )
        |> debug("can #{verb_slug}")

      can_urls = policy_circles_urls(actor_id, can_circles)

      Map.put(
        acc,
        "can#{policy_verb}",
        %{
          "automaticApproval" => if(can_urls != [], do: can_urls, else: [actor_id])
        }
        |> Enums.maybe_put(
          "manualApproval",
          # NOTE: currently assuming that we have a request/approve or deny flow only for requests)
          if policy_verb == "Quote" do
            if can_urls == [] and can_request_urls == [] do
              #  nobody can even request 
              [actor_id]
            else
              can_request_urls -- can_urls
            end
          end
        )
      )
    end)
    |> maybe_unrestrict_for_recipients(
      opts[:mentioned_characters] || [],
      object,
      include_verbs,
      actor_id
    )
    |> debug("interaction_policy")
    |> then(fn policy ->
      public_uri = ActivityPub.Config.public_uri()

      %{"interactionPolicy" => policy}
      # the same fact `canReply` states, in the vocabulary the PeerTube family reads, so read off the policy rather than asked of boundaries again. Stated only for an object the public can reach at all: a mentions-only post names nobody public under ANY verb by virtue of its addressing, and `false` there is read on the other side as a lock (`Threads.ap_receive_comments_enabled/4`), refusing the reply of the very person it was addressed to
      |> Enums.maybe_put(
        "commentsEnabled",
        if Enum.any?(policy, fn {_verb, rule} ->
             public_uri in e(rule, "automaticApproval", [])
           end) do
          public_uri in e(policy, "canReply", "automaticApproval", [])
        end
      )
    end)
  end

  # A mentioned user may interact unless a non-empty `automaticApproval` leaves them out. So on an object the public can't reach, a verb stated author-only that every mentioned recipient may do is stated as `{}` instead, which the spec reads as "anyone who can see it", and so its recipients. The mentioned come from the caller's `determine_recipients/4`
  defp maybe_unrestrict_for_recipients(
         policy,
         mentioned_characters,
         object,
         include_verbs,
         actor_id
       ) do
    public_uri = ActivityPub.Config.public_uri()

    if mentioned_characters == [] or
         Enum.any?(policy, fn {_verb, rule} -> public_uri in e(rule, "automaticApproval", []) end) do
      policy
    else
      # their locality decides which of their circles apply, so preloaded once here rather than per check
      mentioned_characters = repo().maybe_preload(mentioned_characters, character: [:peered])

      Map.new(include_verbs, fn {verb_slug, policy_verb} ->
        key = "can#{policy_verb}"
        rule = policy[key]

        author_only? =
          rule["automaticApproval"] == [actor_id] and
            (rule["manualApproval"] || []) -- [actor_id] == []

        if author_only? and
             Enum.all?(mentioned_characters, &Bonfire.Boundaries.can?(&1, verb_slug, object)),
           do: {key, %{}},
           else: {key, rule}
      end)
    end
  end

  defp policy_circles_urls(actor_id, circles) do
    Enum.map(circles, fn
      :guest ->
        ActivityPub.Config.public_uri()

      :activity_pub ->
        ActivityPub.Config.public_uri()

      :followers ->
        Bonfire.Federate.ActivityPub.AdapterUtils.actor_collection(actor_id, "followers")

      :followed ->
        Bonfire.Federate.ActivityPub.AdapterUtils.actor_collection(actor_id, "following")

      _ ->
        nil
    end)
    |> Enum.uniq()
    |> Enum.reject(&is_nil/1)
  end

  def get_followers(actor_or_character, purpose_or_current_actor \\ nil, preload \\ nil)

  def get_followers(%Actor{} = actor, purpose_or_current_actor, preload) do
    # debug(actor)
    character_id_from_actor(actor)
    |> debug("character")
    |> get_followers(purpose_or_current_actor, preload)
  end

  def get_followers(character, purpose_or_current_actor, preload) do
    get_followers(character, purpose_or_current_actor, preload, [])
  end

  def get_followers(%Actor{} = actor, purpose_or_current_actor, preload, extra_opts) do
    character_id_from_actor(actor)
    |> get_followers(purpose_or_current_actor, preload, extra_opts)
  end

  def get_followers(character, purpose_or_current_actor, preload, extra_opts) do
    maybe_apply(
      Bonfire.Social.Graph.Follows,
      :all_subjects_by_object,
      [character, set_list_follow_opts(purpose_or_current_actor, preload) ++ extra_opts],
      fallback_return: []
    )
  end

  def character_id_from_actor(actor),
    do: e(actor, :pointer, nil) || actor.pointer_id || Characters.by_username!(actor.username)

  def set_list_follow_opts(purpose_or_current_actor, preload \\ nil) do
    case purpose_or_current_actor do
      %{} -> [current_user: purpose_or_current_actor]
      :deletion -> [skip_boundary_check: true, preload: preload]
      :activity -> [skip_boundary_check: true, preload: preload]
      :publish -> [skip_boundary_check: true, preload: preload]
      # :public -> [preload: preload]
      _ -> [preload: preload]
    end
  end

  # when set in the process dict, `activity_character/1`'s unresolved-actor fallback to the service
  # character logs a `warn` instead of a `:test`-raising `err` (the resilient incoming pipeline sets
  # it, since relay / 404 / Tombstone actors are expected there)
  @service_character_fallback_flag :bonfire_ap_service_character_fallback

  def allow_service_character_fallback, do: Process.put(@service_character_fallback_flag, true)

  def activity_character(%{data: %{"type" => type, "actor" => actor}})
      when is_in(type, ["Delete", "Tombstone"]) do
    get_character(actor, skip_boundary_check: true)
  end

  def activity_character(%{data: %{"type" => "Tombstone"}} = actor) do
    get_character(actor, skip_boundary_check: true)
  end

  def activity_character(%{data: %{} = data}) do
    activity_character(data)
  end

  def activity_character(%{"actor" => actor}) do
    activity_character(actor)
  end

  def activity_character(%{"id" => actor, "type" => type})
      when is_in(type, :supported_actor_types) == true and is_binary(actor) do
    activity_character(actor)
  end

  def activity_character(actor) when is_binary(actor) do
    info(actor, "AP - receive - get activity_character")
    # FIXME to handle actor types other than Person/User
    with {:error, e} <-
           get_or_fetch_and_create_by_uri(actor,
             fetch_collection: false,
             return_tombstones: true
           )
           |> preload_character_locality()
           |> debug("fetched actor") do
      # falling back to the service character means we couldn't resolve the actor. By default
      # surface it loudly (`err` raises in `:test`) to catch unexpected unresolved actors; but
      # callers that expect this (the resilient incoming pipeline — relay / 404 / Tombstone actors)
      # opt into a quiet warn via `allowing_service_character_fallback/1`.
      if Process.get(@service_character_fallback_flag) do
        warn(
          e,
          "AP - could not find local character for the actor, fallback to service character"
        )
      else
        err(e, "AP - could not find local character for the actor, fallback to service character")
      end

      {:ok, get_or_create_service_character()}
    end
  end

  def activity_character(%{"object" => object}) do
    activity_character(object)
  end

  def activity_character(%{"attributedTo" => actors}) when is_list(actors) do
    actor =
      Enum.find(actors, &(&1["type"] == "Person")) ||
        Enum.find(actors, &(&1["type"] == "Group")) ||
        List.first(actors)

    activity_character(actor)
  end

  def activity_character(%{"attributedTo" => actor}) do
    activity_character(actor)
  end

  def activity_character(%{actor: actor}) do
    activity_character(actor)
  end

  def activity_character(actor) do
    error(actor, "AP - could not find an actor in the activity or object")
    {:ok, get_or_create_service_character()}
  end

  # the resolved subject flows into boundarised queries (`subject_ids_with_locality`), which
  # classify locality WITHOUT fetching — so preload `:peered` at this binding (superset: the
  # subject can be a User, Character, etc — pruned per schema)
  defp preload_character_locality({:ok, character}),
    do: {:ok, repo().maybe_preload(character, [:peered, character: [:peered]], prune: true)}

  defp preload_character_locality(other), do: other

  @doc """
  Resolve a URI, @handle, or bare domain to an actor or instance circle without adding it anywhere.

  Bare domains and instance-level URLs resolve to an instance circle via `Instances`.
  Actor URLs and webfinger handles are fetched remotely.

  Pass the circle the result will be added to as `opts[:circle]`. When it is an allowlist or blocklist circle, allowlist checks are bypassed, so an actor can be resolved in allowlist-only mode in order to be allowed (or blocked). For any other circle, or none, resolving respects the allowlist.

  Returns `{:ok, subject}`.
  """
  def resolve_uri(uri, current_user, opts \\ []) when is_binary(uri) do
    alias Bonfire.Federate.ActivityPub.Instances

    is_bare_domain =
      not String.contains?(uri, "@") and
        not String.starts_with?(uri, "http") and
        not String.contains?(uri, "/")

    parsed_path = URI.parse(uri).path

    is_instance_url =
      not String.contains?(uri, "@") and
        String.starts_with?(uri, "http") and
        (is_nil(parsed_path) or parsed_path == "" or parsed_path == "/")

    if is_bare_domain or is_instance_url do
      host = if is_bare_domain, do: uri, else: Bonfire.Common.URIs.base_domain(uri)

      # For full HTTP URLs (not bare domains), check local cache/Peered first —
      # some single-user instances use the root URL as their AP actor ID.
      # Bare domains are unambiguously instance identifiers; skip this check for them.
      with false <- is_bare_domain,
           {:ok, actor} <- get_character_by_ap_id(uri) do
        {:ok, actor}
      else
        _ ->
          with {:ok, instance_circle} <- Instances.get_or_create_instance_circle(host),
               instance_circle when not is_nil(instance_circle) <- instance_circle do
            {:ok, instance_circle}
          else
            nil -> {:error, "Could not resolve instance"}
            other -> other
          end
      end
    else
      # federation_mode: true bypasses allowlist check so users can resolve actors even in allowlist-only mode
      # get_by_url_ap_id_or_username(uri,
      #   current_user: current_user,
      #   federation_mode: true
      # )
      # the bypass is only for adding to an allowlist or blocklist, otherwise any non-allowlisted actor could be fetched and added to an ordinary circle
      if federation_list_circle?(opts[:circle]) do
        get_by_url_ap_id_or_username(uri, current_user: current_user, federation_mode: true)
      else
        # archipelago (allowlist-only) mode limits who we federate with, not who someone puts in their circles: an actor already known here is added as the member search would add them, and an unknown non-allowlisted one is still refused by the fetch itself
        # with {:ok, subject} <- get_by_url_ap_id_or_username(uri, current_user: current_user),
        #      true <-
        #        federation_allowed?(subject, current_user: current_user, skip_block_check: true) ||
        #          {:error, :not_allowed} do
        #   {:ok, subject}
        # end
        get_by_url_ap_id_or_username(uri, current_user: current_user)
      end
    end
  end

  # Allowlist and blocklist circles, per-user (stereotyped) or instance-wide (the built-in stereotype circle itself)
  defp federation_list_circle?(nil), do: false

  defp federation_list_circle?(circle) do
    alias Bonfire.Boundaries.Circles

    ids =
      Circles.ids_for_stereotypes([:allow_them | Bonfire.Boundaries.Blocks.types_blocked(:block)])

    Circles.is_stereotype?(circle, ids) or
      (is_struct(circle) and
         e(repo().maybe_preload(circle, :stereotyped), :stereotyped, :stereotype_id, nil) in ids)
  end

  @doc """
  Resolve a URI, @handle, or bare domain and add the result to a circle.

  Returns `{:ok, subject}` where subject is the actor or instance circle that was added.
  """
  def add_to_circle_by_uri(uri, circle, current_user) when is_binary(uri) do
    alias Bonfire.Boundaries.Circles

    # the person's own circle, their allowlist and blocklist stereotypes included, which `add_to_circles/3` would refuse them as it only lets someone change circles they manage
    with {:ok, _} <- Circles.get_for_caretaker(uid(circle), current_user),
         {:ok, subject} <- resolve_uri(uri, current_user, circle: circle),
         {:ok, _} <- Circles.add_to_circles(subject, circle, skip_boundary_check: true) do
      {:ok, subject}
    end
  end
end
