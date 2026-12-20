# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Federate.ActivityPub.Adapter do
  @moduledoc """
  Adapter functions delegated from the `ActivityPub` Library
  """

  alias Bonfire.Federate.ActivityPub.AdapterUtils
  import AdapterUtils, only: [log: 1]

  use Bonfire.Common.Utils

  # alias Bonfire.Common.Needles
  alias Bonfire.Common.URIs
  alias Bonfire.Me.Characters
  alias Bonfire.Federate.ActivityPub.ActorDelegation
  alias Bonfire.Federate.ActivityPub.Incoming
  alias Bonfire.Federate.ActivityPub.Outgoing
  alias ActivityPub.Actor
  alias ActivityPub.Object

  import Bonfire.Federate.ActivityPub, except: [federation_allowed?: 2]
  import Untangle

  @behaviour ActivityPub.Federator.Adapter

  def base_url() do
    Bonfire.Common.URIs.base_url()
  end

  def get_multi_tenant_context do
    Bonfire.Common.TestInstanceRepo.get_parent_instance_meta()
  end

  def set_multi_tenant_context(context) do
    Bonfire.Common.TestInstanceRepo.set_child_instance(context)
  end

  @doc """
  Process incoming activities
  """
  def handle_activity(activity) do
    # Incoming.Worker.enqueue("handle_activity", %{
    #   "activity_id" => activity.id
    #   # "activity" => activity
    # })

    # case
    Incoming.receive_activity(activity)
    |> refusal_to_cancel()

    # |> debug("receive done") do
    #   nil -> activity
    #   received -> received
    # end
  end

  # a refusal that a retry won't change (a 4xx `Bonfire.Fail`, eg. a reply the boundaries don't allow) ends the job, cancelled with the failure's code and its message as the detail (Federation Status writes the code out in the viewer's language), instead of being retried and reported
  defp refusal_to_cancel(
         {:error, %{__struct__: Bonfire.Fail, code: code, status: status, message: message}}
       )
       when status in 400..499,
       do: {:cancel, {code, message}}

  # a module chain that ended with no match is as unmatched on a retry: it carries its reason, or none (`:ignore`)
  defp refusal_to_cancel({:no_federation_module_match, {reason, _attrs}}) when is_binary(reason),
    do: {:cancel, {:no_federation_module_match, reason}}

  defp refusal_to_cancel({:no_federation_module_match, _}),
    do: {:cancel, :no_federation_module_match}

  defp refusal_to_cancel(result), do: result

  # Generic collection read: route by collection type to the owning extension's FederationModule
  # (e.g. Pins owns "featured"), which supplies the member ap_ids / count. Returns `nil` for any
  # collection type no module claims, so the AP lib falls back to its GenericCollectionStore
  # (used by keyPackages). Keeps this adapter free of per-collection (Pins-specific) logic.
  # Owning module returns its members as **local pointer ids** (its natural shape); this adapter
  # shapes them to what serving/delivery asked for via `opts[:return]`:
  # `:ap_ids` (default — cheap canonical URLs, no AP object build), `:ap_objects` (loaded
  # `%ActivityPub.Object{}`), `:pointer_ids` (as-is), `:pointers` (loaded host pointers/objects).
  def collection_items(%Object{} = collection, opts \\ []) do
    case collection_via_module(collection, :collection_items, opts) do
      pointer_ids when is_list(pointer_ids) -> shape_members(pointer_ids, opts[:return])
      _ -> nil
    end
  end

  def collection_total(%Object{} = collection, opts \\ []),
    do: collection_via_module(collection, :collection_total, opts)

  # A collection of another instance that we fetched, applied by the module that claims its type (`{:collection, type}`, as for serving ours): a group's `members` by `Bonfire.Classify.Categories`
  def handle_remote_collection(%{type: type} = collection, items) do
    with {:ok, module} <-
           Bonfire.Federate.ActivityPub.FederationModules.federation_module({:collection, type}) do
      maybe_apply(module, :handle_remote_collection, [collection, items],
        fallback_return: {:ok, :ignored}
      )
    else
      _ -> {:ok, :ignored}
    end
  end

  # whether to serve who is in a collection or only how many. The members and the followers of a group are its roster, and the group says whether it lists it. Anything else is listed
  # A group's members are listed to whoever may read its roster (`Categories.roster_listed?/1`), and to a signed requester who is a member of it, can moderate it, or is an instance admin where it is hosted (`Categories.roster_visible?/2`): a member of a group on another server reads who else is in it, as Mobilizon's members do
  def items_listed?(%Object{data: %{"id" => collection_id}}, "members", requester) do
    case ActivityPub.Utils.parse_collection_ap_id(collection_id) do
      {:ok, "members", group_id} ->
        roster_listed?(group_id) or roster_visible_to?(group_id, requester)

      _ ->
        true
    end
  end

  # only a `Group` actor can be a group, so a person's followers (the common case) cost no lookup
  def items_listed?(%Actor{data: %{"type" => "Group"}} = actor, "followers", _requester),
    do: roster_listed?(AdapterUtils.character_id_from_actor(actor))

  def items_listed?(_actor_or_collection, _kind, _requester), do: true

  # was `items_listed?/2`, which had no requester:
  # def items_listed?(%Object{data: %{"id" => collection_id}}, "members") do
  #   case ActivityPub.Utils.parse_collection_ap_id(collection_id) do
  #     {:ok, "members", group_id} -> roster_listed?(group_id)
  #     _ -> true
  #   end
  # end

  defp roster_visible_to?(_group_id, nil), do: false

  defp roster_visible_to?(group_id, requester) do
    with viewer when is_binary(viewer) <- e(requester, :pointer_id, nil) || e(requester, :id, nil),
         {:ok, group} <- Bonfire.Common.Needles.get(group_id, skip_boundary_check: true) do
      group = repo().maybe_preload(group, character: [:peered])

      maybe_apply(Bonfire.Classify.Categories, :roster_visible?, [group, viewer],
        fallback_return: false
      ) == true
    else
      _ -> false
    end
  end

  # Whether a local actor may be served over ActivityPub by any route: its own boundaries must let the `activity_pub` circle read it (`AdapterUtils.character_ap_readable?/2`), as for what it sends (`Outgoing.federate_outgoing?/2`). One that can't be found here is not this check's to refuse.
  # a cached local actor carries its character, so there is nothing to look up
  defp servable?(%{pointer: %{id: _} = character}),
    do: AdapterUtils.remotely_reachable?(character)

  defp servable?(username_or_ap_id) when is_binary(username_or_ap_id) do
    case AdapterUtils.get_character(username_or_ap_id, skip_boundary_check: true) do
      {:ok, character} -> AdapterUtils.remotely_reachable?(character)
      _ -> true
    end
  end

  defp servable?(%{username: username}) when is_binary(username), do: servable?(username)
  defp servable?(_), do: true

  defp roster_listed?(group_or_id),
    do:
      maybe_apply(Bonfire.Classify.Categories, :roster_listed?, [group_or_id],
        fallback_return: true
      ) != false

  defp shape_members(pointer_ids, :pointer_ids), do: pointer_ids

  defp shape_members(pointer_ids, :pointers),
    do: Bonfire.Common.Needles.list!(pointer_ids, skip_boundary_check: true)

  defp shape_members(pointer_ids, :ap_objects), do: Object.list_cached(pointer_ids)

  defp shape_members(pointer_ids, _ap_ids) do
    # load + preload each member's locality assocs at SOURCE so `canonical_url` doesn't trip the
    # preload-at-source guard per member (collection members are mixed types — pinned objects and
    # actors — hence the superset + `prune: true`)
    shape_members(pointer_ids, :pointers)
    # `:shared_user` because `canonical_url/1` picks the `/pub/<type>/` segment from it (a person vs an organisation), needed by any collection whose members are ACTORS — `moderators` is the first, `featured` holds objects
    |> repo().maybe_preload(
      [:peered, :shared_user, character: [:peered], created: [:peered]],
      prune: true
    )
    |> Enum.map(&URIs.canonical_url/1)
    |> Enum.reject(&is_nil/1)
  end

  # cheap registry lookup (no fetching): does any FederationModule handle this query? Used by the
  # lib to infer routing (e.g. store-backed collections are those no adapter handles).
  def adapter_handles?(query) do
    # the registry holds the declared modules, enabled or not: one that is disabled handles nothing
    case Bonfire.Federate.ActivityPub.FederationModules.federation_module(query) do
      {:ok, module} -> Bonfire.Common.Extend.module_enabled?(module)
      _ -> false
    end
  end

  defp collection_via_module(%{data: %{"id" => id}} = collection, fun, opts) do
    with {:ok, type, _uuid} <- ActivityPub.Utils.parse_collection_ap_id(id),
         {:ok, module} <-
           Bonfire.Federate.ActivityPub.FederationModules.federation_module({:collection, type}) do
      maybe_apply(module, fun, [collection, opts], fallback_return: nil)
    else
      _ -> nil
    end
  end

  defp collection_via_module(_collection, _fun, _opts), do: nil

  def get_follower_local_ids(actor, purpose_or_current_actor \\ nil) do
    # debug(actor)
    AdapterUtils.get_followers(actor, purpose_or_current_actor, :subject_id_only)
    |> List.flatten()

    # |> Enum.map(&id(&1))
  end

  # paged variant: same visibility semantics as the 2-arity, but paged + ordered in SQL
  def get_follower_local_ids(actor, purpose_or_current_actor, opts) when is_list(opts) do
    maybe_apply(
      Bonfire.Social.Graph.Follows,
      :page_follower_ids,
      [
        AdapterUtils.character_id_from_actor(actor),
        AdapterUtils.set_list_follow_opts(purpose_or_current_actor, :subject_id_only) ++ opts
      ],
      fallback_return: []
    )
    |> List.flatten()
    # a local user blocked instance-wide is deactivated, and not named as anyone's follower
    |> then(&maybe_apply(Bonfire.Me.Users, :check_active, [&1], fallback_return: &1))
  end

  @doc """
  Whether another interaction of this type by this actor with this object would be a duplicate, so the lib can discard it before ingesting it.

  The module that owns the interaction answers when it defines `duplicate?/2`, by the rule it applies to a local one (`Bonfire.Social.Boosts.duplicate?/2`: a repeat boost as `can_reboost_after` allows). Otherwise it is answered from the EDGE, not from stored activities, which is what makes a repeat-after-undo work: `Boosts.unboost/3` deletes the edge, so a genuine re-announce is not suppressed, while a remote's dual emission (two announces of the same object, seconds apart) is.
  """
  def activity_exists?(type, actor_ap_id, object) do
    with {:ok, module} <-
           Bonfire.Federate.ActivityPub.FederationModules.federation_module(type),
         # the registry holds the declared modules, enabled or not: a disabled one answers nothing
         true <- Bonfire.Common.Extend.module_enabled?(module),
         {:ok, subject} <- AdapterUtils.get_character_by_ap_id(actor_ap_id),
         {:ok, pointable} <- AdapterUtils.return_pointable(object, skip_boundary_check: true) do
      # ask the owning module first: whether another would be a duplicate by its own rule, else whether one exists, so anything that is not edge-shaped can still answer for itself; otherwise fall back to trying as an Edge, which covers the interactions that are (boost, like, flag, follow). `Edges.exists?/4` takes the context module, which is exactly what the registry hands back, so neither path needs a per-type mapping here
      cond do
        Code.ensure_loaded?(module) and function_exported?(module, :duplicate?, 2) ->
          module.duplicate?(subject, pointable)

        function_exported?(module, :exists?, 2) ->
          module.exists?(subject, pointable)

        true ->
          maybe_apply(
            Bonfire.Social.Edges,
            :exists?,
            [module, subject, pointable, [skip_boundary_check: true]],
            fallback_return: false
          )
      end == true
    else
      _ -> false
    end
  end

  def count_followers(actor, purpose_or_current_actor \\ nil) do
    maybe_apply(
      Bonfire.Social.Graph.Follows,
      :count_followers,
      [
        AdapterUtils.character_id_from_actor(actor),
        AdapterUtils.set_list_follow_opts(purpose_or_current_actor, :subject_id_only)
      ],
      fallback_return: 0
    )
  end

  def get_following_local_ids(%Actor{} = actor, purpose_or_current_actor \\ nil) do
    with {:ok, character} <- Characters.by_username(actor.username) do
      maybe_apply(
        Bonfire.Social.Graph.Follows,
        :all_objects_by_subject,
        [character, AdapterUtils.set_list_follow_opts(purpose_or_current_actor, :object_id_only)],
        fallback_return: []
      )
      |> List.flatten()

      # |> Enum.map(&id(&1))
    end
  end

  # paged variant — see get_follower_local_ids/3
  def get_following_local_ids(%Actor{} = actor, purpose_or_current_actor, opts)
      when is_list(opts) do
    with {:ok, character} <- Characters.by_username(actor.username) do
      maybe_apply(
        Bonfire.Social.Graph.Follows,
        :page_followed_ids,
        [
          character,
          AdapterUtils.set_list_follow_opts(purpose_or_current_actor, :object_id_only) ++ opts
        ],
        fallback_return: []
      )
      |> List.flatten()
    end
  end

  def count_following(%Actor{} = actor, purpose_or_current_actor \\ nil) do
    with {:ok, character} <- Characters.by_username(actor.username) do
      maybe_apply(
        Bonfire.Social.Graph.Follows,
        :count_followed,
        [
          character,
          AdapterUtils.set_list_follow_opts(purpose_or_current_actor, :object_id_only)
        ],
        fallback_return: 0
      )
    end
  end

  @doc """
  URI-only sibling of `get_actors_by_ids/1` (for AP collection pages): one batched load + preload,
  no actor formatting, nothing written to the actor cache. Input order kept; unknown ids dropped.
  """
  def get_actor_ap_ids_by_ids([]), do: []

  def get_actor_ap_ids_by_ids(ids) when is_list(ids) do
    known =
      ids
      |> Bonfire.Common.Needles.list!(skip_boundary_check: true)
      # exactly what `canonical_url` reads: `peered` for remote URIs, `username` for local ones,
      # `shared_user` to type organisations vs persons — all batched, none lazily
      |> repo().maybe_preload([:shared_user, character: [:peered]], prune: true)
      |> Map.new(&{&1.id, &1})

    ids
    |> Enum.map(fn id ->
      case known[id] do
        nil -> nil
        character -> URIs.canonical_url(character, preload_if_needed: false)
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Whose followers get `received`, a remote reply to `post` (or an edit or a deletion of one), forwarded to them (ActivityPub 7.1.2, see `ActivityPub.Federator.Forwarder`): the local authors of the post and of its ancestors, and the local boosters and quoters of the post (`AdapterUtils.local_actor_ids_to_forward_to/1`).

  `:relayed_by_group` when a group we host relays `received` already, by the group relay's own rule: a `Create` the group is addressed in, or whose thread is in it, which its auto-boost announces (`AdapterUtils.local_group_audiences/2`, as the incoming post is placed by); anything else the group announces (`AdapterUtils.group_announce_target_of_activity/1`).
  """
  def forward_to_followers_of_actors(%{pointer_id: post_id}, received) when is_binary(post_id) do
    if relayed_by_local_group?(received) do
      :relayed_by_group
    else
      post_id
      |> AdapterUtils.local_actor_ids_to_forward_to()
      |> ActivityPub.Actor.list_cached()
    end
  end

  # an object we hold only as AP data, which no post of ours is in
  def forward_to_followers_of_actors(_post, _received), do: []

  defp relayed_by_local_group?(%{"type" => "Create", "object" => %{} = object} = received),
    do: AdapterUtils.local_group_audiences(received, object) != []

  defp relayed_by_local_group?(received),
    do: not is_nil(AdapterUtils.group_announce_target_of_activity(%{data: received}))

  # NOTE: for anything already addressed at publish time (see `AdapterUtils.determine_recipients/4`, which puts boundary-granted recipients in `bto`/`bcc`), those recipients arrive here in `addressed_pointer_ids` and are excluded at the SQL level by `get_followers`, so the expensive `bonfire_boundaries_summary` grants query is skipped by the `followers != []` guard rather than being re-run.
  def external_followers_for_activity(actor, activity_data, addressed_pointer_ids \\ []) do
    if rsvp_activity?(activity_data),
      do: {:ok, []},
      else: external_followers_from_boundaries(actor, activity_data, addressed_pointer_ids)
  end

  # an answer to an event goes to the organiser alone, which the activity already names: no boundary query for who else may see it
  @rsvp_types ["Join", "Leave", "TentativeAccept"]
  @rsvp_object_types ["Event", "Invite"]

  defp rsvp_activity?(%{"type" => "Undo", "object" => undone}),
    do: rsvp_activity?(undone_activity_data(undone))

  defp rsvp_activity?(%{"type" => type, "object" => object}) when type in @rsvp_types,
    do: rsvp_object_type(object) in @rsvp_object_types

  defp rsvp_activity?(_), do: false

  # an `Undo` names what it undoes by id, or embeds it
  defp undone_activity_data(%{} = data), do: data

  defp undone_activity_data(id) when is_binary(id) do
    case ActivityPub.Object.get_cached(ap_id: id) do
      {:ok, %{data: data}} -> data
      _ -> nil
    end
  end

  defp undone_activity_data(_), do: nil

  defp rsvp_object_type(%{"type" => type}), do: type

  defp rsvp_object_type(id) when is_binary(id) do
    case ActivityPub.Object.get_cached(ap_id: id) do
      {:ok, %{data: %{"type" => type}}} -> type
      _ -> nil
    end
  end

  defp rsvp_object_type(_), do: nil

  defp external_followers_from_boundaries(actor, activity_data, addressed_pointer_ids) do
    with ap_object when is_binary(ap_object) <-
           e(activity_data, "object", "id", nil) || e(activity_data, "object", nil),
         {:ok, object} <-
           ActivityPub.Object.get_cached(ap_id: ap_object),
         object when is_binary(object) or is_struct(object) <-
           e(object, :pointer, nil) || object.pointer_id,
         character when is_struct(character) or is_binary(character) <-
           AdapterUtils.character_id_from_actor(actor) |> info("character_id_from_actor") do
      AdapterUtils.external_recipients_for_object(character, object,
        exclude_ids: addressed_pointer_ids
      )
    else
      e ->
        warn(e, "Could not find the object or actor?")
        debug(actor, "actor")
        debug(activity_data, "activity")
        {:ok, []}
    end
  end

  def get_actor_by_id(id) when is_binary(id) do
    with {:ok, character} <- AdapterUtils.get_character_by_id(id) |> debug(id) do
      get_actor_by_id(character)
    end
  end

  def get_actor_by_id(%{id: id} = character) when is_struct(character) do
    with true <- AdapterUtils.is_local?(character) or id in AdapterUtils.service_character_ids(),
         %ActivityPub.Actor{} = actor <- AdapterUtils.character_to_actor(character) do
      {:ok, actor}
    end
  end

  # batch sibling of `get_actor_by_id/1` (for `Actor.list_cached/2`): one `Needles.list!` + preload,
  # then format each local character. `skip_boundary_check: true` matches the single
  # `get_character_by_id` default for federation actor resolution.
  def get_actors_by_ids(ids) when is_list(ids) do
    ids
    |> Bonfire.Common.Needles.list!(skip_boundary_check: true)
    # preload what actor formatting needs, at the source and BEFORE `character_to_actor` (mirroring the single-actor `get_character` path): `character: [:peered]` for locality + the ULID `canonical_url`, and `:shared_user` so it's typed Person vs Organization
    |> repo().maybe_preload([:actor, :settings, :profile, :shared_user, character: [:peered]])
    |> Enum.flat_map(fn character ->
      # `character_to_actor` → `format_actor` accepts the (virtual) pointer directly; non-locals nil
      case AdapterUtils.character_to_actor(character) do
        %ActivityPub.Actor{} = actor -> [actor]
        _ -> []
      end
    end)
  end

  def get_actor_by_username(username) do
    with {:ok, character} <- AdapterUtils.get_character_by_username(username),
         %ActivityPub.Actor{} = actor <- AdapterUtils.character_to_actor(character) do
      {:ok, actor}
    end
  end

  def get_actor_by_ap_id(ap_id) do
    AdapterUtils.get_local_actor_by_ap_id(ap_id)
    # case   AdapterUtils.get_actor_by_ap_id(ap_id) do
    #   nil ->
    #     debug(ap_id, "assume looking up a local character")

    #     with {:ok, character} <- AdapterUtils.get_local_character_by_ap_id(ap_id) do
    #       AdapterUtils.character_to_actor(character)
    #     end

    #   actor ->
    #     actor
    # end
  end

  # def redirect_to_object(id) do
  #   if System.get_env("LIVEVIEW_ENABLED", "true") == "true" do
  #     url = object_url(id)
  #     if !String.contains?(url, "/404"), do: url
  #   end
  # end

  def redirect_to_actor(username) do
    if System.get_env("LIVEVIEW_ENABLED", "true") == "true" do
      case AdapterUtils.get_character_by_username(username) do
        {:ok, character} ->
          url = Bonfire.Me.Characters.character_url(character)
          if !String.contains?(url, "/404"), do: url

        _ ->
          nil
      end
    end
  end

  # a new key for an actor that had none (`ActivityPub.Safety.Keys.ensure_keys_present/1`): written only if the actor still has no key, in one statement, as requests that make a key at once must all end up with the first one saved; the actor returned carries the key then stored, read again, as the one we were given was loaded before it
  def update_local_actor(actor, %{keys: pem, keep_stored_keys: true}) when is_binary(pem) do
    with {:ok, character} <- AdapterUtils.get_or_fetch_character_by_ap_id(actor) do
      import Ecto.Query, only: [from: 2]

      {_count, _} =
        repo().insert_all(
          Bonfire.Data.ActivityPub.Actor,
          [%{id: id(character), signing_key: pem}],
          conflict_target: [:id],
          on_conflict:
            from(a in Bonfire.Data.ActivityPub.Actor,
              where: is_nil(a.signing_key),
              update: [set: [signing_key: fragment("EXCLUDED.signing_key")]]
            )
        )

      actor_with_stored_key(character)
    end
  end

  # more keys for an actor that has some (`ActivityPub.Safety.Keys.mldsa_keypair/2` adds its ML-DSA key after the RSA key): written only if the keys stored are still the ones the new text was made from, in one statement, so that of requests adding a key at once, one wins and the others see its key instead of replacing it; the actor returned carries the keys then stored
  def update_local_actor(actor, %{keys: pem, expect_stored_keys: expected})
      when is_binary(pem) and is_binary(expected) do
    with {:ok, character} <- AdapterUtils.get_or_fetch_character_by_ap_id(actor) do
      import Ecto.Query, only: [from: 2]

      character_id = id(character)

      from(a in Bonfire.Data.ActivityPub.Actor,
        where: a.id == ^character_id and a.signing_key == ^expected
      )
      |> repo().update_all(set: [signing_key: pem])

      actor_with_stored_key(character)
    end
  end

  def update_local_actor(actor, params) do
    case AdapterUtils.get_or_fetch_character_by_ap_id(actor) do
      # {:error, :not_found} ->
      #   warn(actor, "no such character, but pretend all good for the case of user Tombstone")
      #   {:ok, actor}

      {:ok, %Bonfire.Data.Identity.Character{} = character} ->
        character_module =
          AdapterUtils.character_module(character)
          |> debug("character_module")

        character =
          character
          |> repo().maybe_preload(:actor)

        # the signing key is written only when one is given, so an update without `:keys` (eg. a local `Update` of the actor) keeps the stored key: an actor has one key for its whole life, as servers that keep the first key they fetch for an actor (eg. GoToSocial) accept no other
        params =
          case e(params, :keys, nil) do
            nil ->
              prepare_local_actor_params(character, params)

            keys ->
              prepare_local_actor_params(character, params)
              |> deep_merge(%{actor: %{id: character.id, signing_key: keys}})
          end

        maybe_apply(
          character_module,
          [:update_local_actor, :update],
          [character, params]
        )

      {:ok, user_etc} ->
        character_module =
          AdapterUtils.character_module(user_etc)
          |> debug("character_module")

        user_etc =
          user_etc
          |> repo().maybe_preload(character: [:actor])

        # as above: the signing key is written only when one is given
        params =
          case e(params, :keys, nil) do
            nil ->
              prepare_local_actor_params(user_etc, params)

            keys ->
              prepare_local_actor_params(user_etc, params)
              |> deep_merge(%{
                character: %{id: user_etc.id, actor: %{id: user_etc.id, signing_key: keys}}
              })
          end

        # FIXME use federation_module?
        maybe_apply(
          character_module,
          [:update_local_actor, :update],
          [user_etc, params]
        )

      other ->
        error(other, "Could not find actor to update")
    end
  end

  # the actor with the key as stored now, read again: the one we were given was loaded before the write
  defp actor_with_stored_key(character) do
    # a character holds its key itself; a user has it on itself, a group under its character (`AdapterUtils.format_actor/2` reads `actor` first, then `character.actor`), so every one of those the struct has is read again: one left loaded from before the write would be read instead of the stored key
    character =
      case character do
        %Bonfire.Data.Identity.Character{} ->
          repo().preload(character, [:actor], force: true)

        %{actor: _} ->
          repo().preload(character, [:actor, character: [:actor]], force: true)

        _ ->
          repo().preload(character, [character: [:actor]], force: true)
      end

    case AdapterUtils.character_to_actor(character) do
      %ActivityPub.Actor{} = saved -> {:ok, saved}
      other -> error(other, "Could not format the actor after saving its key")
    end
  end

  defp prepare_local_actor_params(user_etc, params) do
    data = e(params, :data, nil) || params

    AdapterUtils.character_module(user_etc)
    |> debug("character_module")

    key_packages = e(params, :key_packages, nil) || e(data, "keyPackages", nil)

    AdapterUtils.maybe_add_aliases(
      user_etc,
      e(params, :also_known_as, nil) || e(data, "alsoKnownAs", nil)
    )

    if is_nil(key_packages),
      do: params,
      else:
        params
        |> deep_merge(%{extra_info: %{id: user_etc.id, info: %{"keyPackages" => key_packages}}})
  end

  # TODO: refactor & move to Me context(s)?

  @doc """
  What an actor declares about ITSELF, which the flattened profile params do not carry.

  Built in one place and passed under one key, because an actor reaches us two ways (created on first sight or updated on a later fetch).

  Vendor vocabularies are already normalised by the AP library (`ActivityPub.Federator.Transformer.fix_openness/1` fills `openness` in from AS2's `manuallyApprovesFollowers`), so this only picks fields, it does not translate them.
  """
  def remote_declarations(data) do
    %{
      # who the group says moderates it: a collection URL (Lemmy, PieFed, NodeBB, Mbin), inline `Person` objects (Smithereen), or absent (Hubzilla, Friendica)
      attributed_to: data["attributedTo"],
      # who may JOIN: `open` / `moderated` / `invite_only`
      openness: data["openness"],
      # whether following needs approval: `false` says anyone may follow, which for an invite-only group (nothing to join) is what makes it public
      manually_approves_followers: data["manuallyApprovesFollowers"],
      # who may start threads: the threadiverse's `lemmy:` term, which PeerTube emits too
      posting_restricted_to_mods: data["postingRestrictedToMods"] == true,
      # whether it's listed: Lemmy 1.0 sends `false` for an Unlisted community, which "doesn't appear in community list"
      discoverable: data["discoverable"],
      # a content warning on the whole group: Lemmy's and PieFed's NSFW community, Mbin's adult magazine. Absent reads as not marked, as for the declarations above
      sensitive: data["sensitive"] == true,
      # what kind of category it is (`Bonfire.Classify.Categories.remote_type/1`): a membership collection (Bonfire, Mobilizon, Smithereen), and FEP-9b2b's `broader`, the group a topic or subgroup is in
      members: ActivityPub.Object.get_ap_id(data["members"]),
      broader: ActivityPub.Object.get_ap_id(data["broader"])
    }
  end

  @doc """
  Restores our copy of a remote actor that its origin deleted and then restored (`Undo{Delete}`, once the origin serves it again). Found by its `Peered` URI, a mixin that survives the deletion, and handed to its character module's `restore_remote/1` (eg. a mirrored group, archived when its origin deleted it).
  """
  def undelete_remote_actor(ap_id) when is_binary(ap_id) do
    with %{id: id} <-
           Bonfire.Common.Repo.get_by(Bonfire.Data.ActivityPub.Peered, canonical_uri: ap_id),
         {:ok, pointer} <-
           Bonfire.Common.Needles.one(id, skip_boundary_check: true, deleted: true),
         module when not is_nil(module) <- AdapterUtils.character_module(pointer) do
      maybe_apply(module, :restore_remote, [id], fallback_return: {:ok, nil})
    else
      _ -> {:ok, nil}
    end
  end

  def update_remote_actor(%{pointer_id: pointer_id} = actor) when is_binary(pointer_id) do
    AdapterUtils.get_character_by_id(pointer_id)
    |> debug("character pre-update")
    ~> update_remote_actor(actor)
  end

  def update_remote_actor(actor) do
    AdapterUtils.get_or_fetch_character_by_ap_id(actor)
    |> debug("character pre-update")
    |> update_remote_actor(actor)
  end

  def update_remote_actor(%struct{} = actor, params) when struct in [Actor, Object] do
    AdapterUtils.get_or_fetch_character_by_ap_id(actor)
    |> debug("character pre-update")
    |> update_remote_actor(params)
  end

  def update_remote_actor(%{} = character, %{data: data}),
    do: update_remote_actor(character, data)

  def update_remote_actor(%{} = character, data) do
    params =
      %{
        profile: %{
          # an actor with no display name (eg. a Mastodon account that never set one) gets its username, as on creation, since the profile requires a name and the whole update would fail otherwise
          name:
            if(empty?(data["name"]),
              do: e(character, :character, :username, nil) || data["preferredUsername"],
              else: data["name"]
            ),
          summary: data["summary"],
          location: e(data["location"], "name", nil),
          icon_id:
            AdapterUtils.maybe_create_icon_object(
              maybe_apply(Bonfire.Files.Media, :extract_ap_icon_url, [data["icon"]],
                fallback_return: nil
              ),
              character
            ),
          image_id:
            AdapterUtils.maybe_create_banner_object(
              maybe_apply(Bonfire.Files.Media, :extract_ap_icon_url, [data["image"]],
                fallback_return: nil
              ),
              character
            )
        },
        # what the actor declares about ITSELF, which the profile fields above don't carry. A character module that needs them (currently groups) re-applies these on update, so a community that promotes a moderator or flips `postingRestrictedToMods` is not stuck with whatever it declared the day we first saw it.
        remote_declarations: remote_declarations(data)
      }
      |> debug("params")

    AdapterUtils.maybe_add_aliases(
      character,
      e(data, :also_known_as, nil) || e(params, "alsoKnownAs", nil)
    )

    # pick up a change of mind about discoverability or indexing, since these are only saved as settings at creation otherwise
    character = AdapterUtils.maybe_save_remote_privacy_flags(character, data)

    maybe_apply_remote_suspension(character, data["suspended"])

    # WIP - support types other than user
    case AdapterUtils.character_module(character) do
      nil ->
        Bonfire.Me.Users.update_remote_actor(character, params)

      character_module ->
        maybe_apply(character_module, [:update_remote_actor, :update], [
          character,
          params
        ])
    end
  end

  def update_remote_actor({:ok, character}, actor) do
    update_remote_actor(character, actor)
  end

  def update_remote_actor(other, actor) do
    info(other, "could not find the character to update, gonna try to create instead")
    maybe_create_remote_actor(actor)
  end

  # An actor its origin suspended is kept, with what it posted, but hidden instance-wide, so it comes back when its origin lifts the suspension (`ActivityPub.Actor.update_actor/5` marks that `suspended: false`). Absent, nothing changes, so a silence a moderator here chose stays
  defp maybe_apply_remote_suspension(character, true = _suspended),
    do:
      Bonfire.Boundaries.Blocks.block(character, :silence,
        scope: :instance_wide,
        skip_boundary_check: true
      )

  defp maybe_apply_remote_suspension(character, false = _suspended),
    do:
      Bonfire.Boundaries.Blocks.unblock(character, :silence,
        scope: :instance_wide,
        skip_boundary_check: true
      )

  defp maybe_apply_remote_suspension(_character, _suspended), do: nil

  @doc """
  For updating an Actor in cache after a User/etc is updated
  """
  def local_actor_updated(character, is_local?) when not is_nil(character) do
    with %ActivityPub.Actor{} = actor <- AdapterUtils.character_to_actor(character) do
      ActivityPub.Actor.set_cache(actor)

      if is_local?,
        do:
          Outgoing.push_actor_update(character)
          |> debug("federated actor Update")
    end

    {:ok, character}
  end

  def maybe_create_remote_actor(actor) when not is_nil(actor) do
    log("AP - maybe_create_remote_actor for #{inspect(actor)}")

    case AdapterUtils.get_or_fetch_character_by_ap_id(actor) do
      {:ok, character} ->
        log("AP - remote actor exists, return it: #{id(character)}")
        # already exists
        {:ok, character}

      e ->
        error(e)
    end
  end

  def get_redirect_url(id_or_username_or_object)

  def get_redirect_url(id_or_username) when is_binary(id_or_username) do
    # IO.inspect(get_redirect_url: id_or_username)
    if is_uid?(id_or_username) do
      URIs.path(id_or_username)
    else
      get_url_by_username(id_or_username)
    end
  end

  def get_redirect_url(%{username: username}) when is_binary(username),
    do: get_url_by_username(username)

  def get_redirect_url(%{pointer: %{id: _id} = pointable}),
    do: URIs.path(pointable)

  def get_redirect_url(%{pointer_id: id}) when is_binary(id),
    do: URIs.path(id)

  def get_redirect_url(%{object: %{id: _id} = object}),
    do: get_redirect_url(object)

  def get_redirect_url(%{data: %{"object" => object}}) when not is_nil(object) do
    with {:ok, object} <- Object.get_cached(ap_id: object) do
      get_redirect_url(object)
    else
      _e -> nil
    end
  end

  def get_redirect_url(%{data: %{"id" => id}}) when is_binary(id),
    do: get_redirect_url(id)

  def get_redirect_url(%{} = object), do: URIs.path(object)

  def get_redirect_url(other) do
    error(other, "Param not recognised")
    nil
  end

  # Resolved to the character's id first, because `URIs.path/1` turns an id into its TYPED path (a group lands on its group page), whereas a bare username can only be read as a person's `/@name`. Unboundarised on purpose: this builds a path rather than serving anything, and the page it leads to applies the viewer's own boundaries. The AP-gated `AdapterUtils.get_character_by_username/2` would refuse exactly the private groups a browser most needs sending somewhere useful.
  # TODO: the redirect answers differently for a private group that exists than for a username that doesn't, so its existence can be probed: answer as for a missing one when the AP routes would not serve the character (`federate_actor?/3`), as they do
  defp get_url_by_username(username) do
    with {:ok, %{id: id}} <- Bonfire.Me.Characters.by_username(username),
         path when is_binary(path) <- URIs.path(id) do
      path
    else
      _ -> URIs.path(username) || "/404"
    end
  end

  def maybe_publish_object(pointer_id, opts) when is_binary(pointer_id) do
    Bonfire.Common.Needles.get(pointer_id, opts)
    |> debug("maybe_publish_object lookup")
    ~> maybe_publish_object(opts)
  end

  def maybe_publish_object(%{} = object, opts) do
    object
    # |> info()
    |> Outgoing.maybe_federate(nil, :create, ..., opts)
  end

  def get_or_create_service_actor() do
    case ActivityPub.Actor.get_cached(pointer: AdapterUtils.service_character_id()) do
      {:ok, %ActivityPub.Actor{local: true} = actor} ->
        {:ok, actor}

      other ->
        # every Bonfire instance uses the SAME hardcoded service character id, and `Actor.get(pointer: …)` looks in `ap_object` (remote objects) before asking us, so another instance's service actor can federate in and shadow ours here. Publishing as it would attribute our own activities to a bot on someone else's server.
        if match?({:ok, %ActivityPub.Actor{}}, other),
          do:
            err(
              other,
              "Ignoring a non-local actor occupying the service character id, using ours instead"
            )

        with %{} = character <- AdapterUtils.get_or_create_service_character(),
             %ActivityPub.Actor{} = actor <-
               AdapterUtils.character_to_actor(character) |> debug("service actor"),
             {:ok, actor} <- ActivityPub.Safety.Keys.ensure_keys_present(actor) do
          {:ok, actor}
        else
          e ->
            error(e, "Cannot create service actor")
        end
    end
  end

  @doc """
  The local user that a signature-authenticated remote `signer` may publish as through
  `local_actor`'s C2S outbox, or nil when that is not allowed.

  Optional lib callback: returning the identity (rather than a yes/no) keeps the user lookup on our
  side. See `Bonfire.Federate.ActivityPub.ActorDelegation` for the policy.
  """
  def maybe_delegated_user(%{username: username} = local_actor, signer)
      when is_binary(username) do
    if ActorDelegation.delegated?(username, signer) do
      # explicit skip_boundary_check: false, publishing AS this actor is an AP-facing authorization, so the actor must be readable by the activity_pub circle (eg. not a nonfederated group)
      case AdapterUtils.get_character_by_ap_id(local_actor, skip_boundary_check: false) do
        {:ok, user} ->
          user

        e ->
          error(e, "Delegation is allowed, but could not resolve the local user to publish as")
          nil
      end
    else
      warn("Not delegted: #{username} cannot be published as by #{inspect(signer)}")
      nil
    end
  end

  def maybe_delegated_user(local_actor, _signer) do
    warn(local_actor, "Delegation could not be checked")
    nil
  end

  def get_locale, do: Bonfire.Common.Localise.get_locale_id()

  # a local actor being SERVED (`:out`, it is `by_actor`, as the AP routes ask) must also be one its own boundaries let reach the fediverse: a group kept off it is served by no route, whatever the instance's federation mode
  def federate_actor?(actor, direction \\ nil, by_actor \\ nil) do
    federation_allowed?(actor, direction: direction, by_actor: by_actor) &&
      (direction != :out or is_nil(by_actor) or servable?(by_actor))
  end

  def transform_outgoing(data, target_host \\ nil, target_actor_id \\ nil)

  # each delivery gets its own file URLs (see `Bonfire.Files.ap_transform_url/3`), everywhere the object has them, so the ones in `content` still match the ones in `attachment`
  def transform_outgoing(%{} = data, target_host, target_actor_id) do
    Enum.reduce(["image", "attachment", "content"], data, fn key, data ->
      case data do
        %{^key => value} when not is_nil(value) and value != [] and value != "" ->
          Map.put(
            data,
            key,
            maybe_apply(
              Bonfire.Files,
              :ap_transform_url,
              [value, target_host, target_actor_id],
              fallback_return: value
            )
          )

        _ ->
          data
      end
    end)
  end

  def transform_outgoing(data, _, _) do
    data
  end

  def federation_allowed?(subject, opts \\ []),
    do: Bonfire.Federate.ActivityPub.federation_allowed?(subject, opts)

  def filter_federation_allowed(subjects, opts \\ []),
    do: Bonfire.Federate.ActivityPub.filter_federation_allowed(subjects, opts)

  # In archipelago (allowlist-only) mode the signature on a fetch is the only way to tell whether the asker is on the allowlist, so every fetch has to carry one, whatever the instance's "require authentication" setting says
  def require_signed_fetch?(), do: Bonfire.Federate.ActivityPub.allowlist_only?()
end
