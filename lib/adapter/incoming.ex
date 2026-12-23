defmodule Bonfire.Federate.ActivityPub.Incoming do
  import Untangle
  use Arrows
  use Bonfire.Common.Utils
  import ActivityPub.Config
  import Bonfire.Federate.ActivityPub
  alias Bonfire.Federate.ActivityPub.AdapterUtils
  # import AdapterUtils, only: [log: 1]
  # alias Bonfire.Federate.ActivityPub.Adapter
  # alias Bonfire.Data.ActivityPub.Peered

  # the following constants are derived from config, so please make any changes/additions there

  @creation_verbs ["Create"]

  # Our own activities that took effect when we made them, so a group relaying them back to us changes nothing here (see the `receive_activity/1` clause that reads this)
  # TODO: a moderated group may want our post held until the group accepts and relays it (`apply_now: false` for a `Create`, as for our moderation there); a relayed-back `Create` that is waiting then has to be applied, as moderation is through `Moderations.confirm_applied/2`, while one already applied still must not
  @applied_when_made ["Create", "Update"]

  # Engagement-ping activity types (e.g. PeerTube `View`) that Bonfire does not model. We skip these cleanly instead of letting them fall through to the fallback store, which tried to persist them and crashed with a DB error that the Oban worker then retried 3×. See #1802.
  # The list now lives in `ActivityPub.Config.skip_activity_types/0` (matched with `is_in/2` in the guard below), so the library skips them before storing them too.
  # @skip_activity_types Application.compile_env(
  #                        :bonfire_federate_activitypub,
  #                        :skip_activity_types,
  #                        ["View", "Listen", "WatchAction"]
  #                      )

  def receive_activity(activity_id) when is_binary(activity_id) do
    info("AP - load the activity data from ID")

    ActivityPub.Object.get_cached!(id: activity_id)
    |> receive_activity()
  end

  # def receive_activity(%{data: %{"type" => type}} = activity)
  #     when type in @skip_activity_types do
  def receive_activity(%{data: %{"type" => type}} = activity)
      when is_in(type, :skip_activity_types) do
    # short-circuit before any actor/object fetch or store
    debug(activity, "AP - '#{type}' activity is not modelled by Bonfire, skipping cleanly")
    {:ok, :skip}
  end

  # One of ours, relayed back by a group hosted elsewhere (FEP-1b12), that took effect when we made it: applying it again would publish it again, which the group would announce again, and so on. Our moderation of a group hosted elsewhere is not in the list: unless it was applied at once (`apply_now`), it waits for the group, and the relayed copy is what applies it (`Moderations.confirm_applied/2`).
  def receive_activity(%{local: true, relayed_by: relayed_by, data: %{"type" => type}} = activity)
      when is_binary(relayed_by) and type in @applied_when_made do
    debug(
      activity.data["id"],
      "AP - one of ours relayed back by #{relayed_by}, already applied here"
    )

    {:ok, :already_applied}
  end

  def receive_activity(
        %{
          is_object: true
        } = object
      ) do
    info("AP - case when an Object comes to us instead of an activity")

    receive_object(nil, object)
  end

  def receive_activity(%{"id" => _} = activity) when not is_map_key(activity, :data) do
    info(activity, "AP - case when the worker gives us activity or object JSON data")
    receive_activity(%{data: activity})
  end

  def receive_activity(
        %{
          object: %{id: _} = object
        } = activity
      ) do
    info("AP - case when the Object comes to us preloaded with the activity")

    receive_activity(activity, object)
  end

  def receive_activity(
        %{
          data: %{
            "target" => target_id
          }
        } = activity
      )
      when is_binary(target_id) do
    info(
      "AP - fetch the #{activity.data["id"]} activity's target_id data from URI when we only have an AP ID: #{target_id}"
    )

    case fetch_final_object(target_id,
           return_tombstones: e(activity.data, "type", nil) == "Delete",
           addressed_to: delivered_to(activity)
         ) do
      {:ok, target} ->
        debug(target, "fetched target")

        receive_activity(
          Map.update(activity, :data, %{"target" => target}, &Map.put(&1, "target", target))
        )
        |> debug("received activity on #{repo()}...")

      _ ->
        {:error, :not_found}
    end
  end

  # A `Remove` of a member as Mobilizon sends it: the object is a Member URL and the group is its `origin`. The URL is served to the group's members only, so it is not fetched here (as the service actor it would be refused) but by the handler, as one of our members of that group
  def receive_activity(
        %{data: %{"type" => "Remove", "origin" => origin, "object" => member_url} = data} =
          activity
      )
      when is_binary(origin) and is_binary(member_url) and not is_map_key(data, "target") do
    info(member_url, "AP - a Remove naming a Member URL, left for the handler to fetch")

    receive_activity(activity, %{data: %{"type" => "Member", "id" => member_url}})
  end

  # An `Undo` that names the undone Like/Follow/Announce by its id alone: if we kept the edge's `Peered` URI (`save_edge_canonical_uri/2`) we undo that edge here, since the activity's AP row may be pruned and its origin cannot be asked for it (that refetch is what the clause below does)
  def receive_activity(%{data: %{"type" => "Undo", "object" => undone_id}} = activity)
      when is_binary(undone_id) do
    case undo_edge_by_ap_id(activity, undone_id) do
      {:ok, _} = done ->
        done

      _ ->
        receive_activity_fetching_object(activity, undone_id)
    end
  end

  def receive_activity(
        %{
          data: %{
            "object" => object_id
          }
        } = activity
      )
      when is_binary(object_id) do
    receive_activity_fetching_object(activity, object_id)
  end

  def receive_activity(
        %{
          data: %{
            "object" => [object_id_1 | _] = object_ids
          }
        } = activity
      )
      when is_binary(object_id_1) do
    receive_activity_fetching_objects(activity, object_ids)
  end

  def receive_activity(
        %{
          data: %{
            "object" => object
          }
        } = activity
      ) do
    info("AP - case #1 when the object comes to us embedded in the activity")

    receive_activity(activity, object)
  end

  def receive_activity(
        %{
          data: %{
            "id" => _
          }
        } = activity
      ) do
    info("AP - case #2 when the activity has no `object` (like with Question)")

    receive_activity(activity, nil)
  end

  @edge_verbs %{
    "Like" => {Bonfire.Data.Social.Like, Bonfire.Social.Likes},
    "Announce" => {Bonfire.Data.Social.Boost, Bonfire.Social.Boosts},
    "Follow" => {Bonfire.Data.Social.Follow, Bonfire.Social.Graph.Follows}
  }

  @doc """
  Keeps the AP id of an incoming Like, Announce or Follow as the `Peered` canonical URI of the edge it made, so a later `Undo` that names it by its id alone (`undo_edge_by_ap_id/2`) can find the edge once the activity's AP row is pruned.

  Limitations: costs one `Peered` insert (plus a Peer get-or-create) per incoming Like, Announce or Follow; does nothing for other activity types, for a local activity, or when `edge` is not the Like/Boost/Follow it made (eg. a follow request); edges made before this was kept have no URI.
  """
  def save_edge_canonical_uri(%{data: %{"type" => type, "id" => ap_id}} = activity, %struct{
        id: edge_id
      })
      when is_map_key(@edge_verbs, type) and is_binary(ap_id) and is_binary(edge_id) do
    {edge_schema, _context} = Map.fetch!(@edge_verbs, type)

    if struct == edge_schema and e(activity, :local, nil) != true do
      Bonfire.Federate.ActivityPub.Peered.save_canonical_uri(edge_id, ap_id, type: :object)
      |> debug("saved canonical uri for the edge")
    end
  end

  def save_edge_canonical_uri(_activity, _edge), do: nil

  @doc """
  Takes back the Like, Announce or Follow that an incoming `Undo` names by its AP id alone, found by the `Peered` URI saved for its edge (`save_edge_canonical_uri/2`). Done only when the edge was made by the Undo's actor.

  A Follow of a group we host that made a membership is found through that membership, and undone as an embedded `Undo` of it is: the membership goes with the follow and the group tells its other members.

  Limitations: finds nothing (`{:error, :not_found}`, and the caller carries on as before) for an edge made before its URI was kept, and for a Follow of a group we host that made no membership (the person already followed, or joined first), as the URI is linked to one record only.
  """
  def undo_edge_by_ap_id(activity, undone_id) when is_binary(undone_id) do
    with edge_id when is_binary(edge_id) <- AdapterUtils.pointer_id_from_ap_object(undone_id),
         {:ok, subject} <- AdapterUtils.activity_character(activity),
         {:ok, _} = done <- undo_linked_record(activity, subject, edge_id, undone_id) do
      done
    else
      other ->
        debug(other, "found no edge of the Undo's actor to undo by the AP id #{undone_id}")
        {:error, :not_found}
    end
  end

  defp undo_linked_record(activity, subject, record_id, undone_id) do
    case repo().get(Bonfire.Data.Edges.Edge, record_id) do
      %{subject_id: subject_id, object_id: object_id, table_id: table_id}
      when is_binary(subject_id) ->
        with {_schema, context} <-
               Enum.find_value(@edge_verbs, fn {_verb, {schema, _} = found} ->
                 if Types.table_id(schema) == table_id, do: found
               end),
             true <- id(subject) == subject_id,
             {:ok, object} <- Bonfire.Common.Needles.get(object_id, skip_boundary_check: true) do
          undo_edge(context, subject, object)
        end

      _ ->
        undo_membership_follow(activity, subject, record_id, undone_id)
    end
  end

  # A Follow of a group we host is linked to the membership it made, not to its follow edge (one URI names one record): the Undo goes the way an embedded one does, which also removes the membership and tells the group
  defp undo_membership_follow(activity, subject, encircle_id, undone_id) do
    with %{circle_id: circle_id, subject_id: subject_id} when is_binary(subject_id) <-
           repo().get(Bonfire.Data.AccessControl.Encircle, encircle_id),
         true <- id(subject) == subject_id,
         group_id when is_binary(group_id) <-
           Utils.maybe_apply(Bonfire.Classify.Categories, :group_of_members_circle, [circle_id]),
         {:ok, group_actor} <- ActivityPub.Actor.get_cached(pointer: group_id) do
      receive_activity(activity, %{
        data: %{
          "type" => "Follow",
          "id" => undone_id,
          "actor" => e(activity.data, "actor", nil),
          "object" => group_actor.ap_id
        }
      })
    end
  end

  defp undo_edge(Bonfire.Social.Likes, subject, object),
    do:
      Utils.maybe_apply(Bonfire.Social.Likes, :unlike, [
        subject,
        object,
        [skip_boundary_check: true, skip_federation: true]
      ])

  defp undo_edge(Bonfire.Social.Boosts, subject, object),
    do:
      Utils.maybe_apply(Bonfire.Social.Boosts, :unboost, [
        subject,
        object,
        [skip_boundary_check: true, skip_federation: true]
      ])

  defp undo_edge(Bonfire.Social.Graph.Follows, subject, object),
    do:
      Utils.maybe_apply(Bonfire.Social.Graph.Follows, :unfollow, [
        subject,
        object,
        [incoming: true]
      ])

  defp receive_activity_fetching_object(activity, object_id) do
    is_deleted? =
      is_in(e(activity.data, "type", nil), ["Delete", "Tombstone"])

    if is_deleted? and
         (object_id == e(activity.data, "actor", nil) or
            e(activity.data, "formerType", nil) in ActivityPub.Config.supported_actor_types()) do
      debug(
        "AP - actor deletion, we skip re-fetching the object as that is done elsewhere #{repo()}"
      )

      receive_activity(activity, object_id)
      |> debug("received deletion activity on #{repo()}...")
    else
      info(
        "AP - fetch the #{activity.data["id"]} activity's object data from URI when we only have an AP ID: #{object_id}"
      )

      # info(activity, "activity")
      case fetch_final_object(object_id,
             return_tombstones: is_deleted?,
             addressed_to: delivered_to(activity)
           ) do
        {:ok, object} ->
          debug(object, "fetched object")

          receive_activity(activity, object)
          |> debug("received activity on #{repo()}...")

        {:error, :not_found} ->
          # if is_deleted? do
          #   receive_activity(activity, object_id)
          #   |> debug("received deletion activity on #{repo()}...")
          # else
          error(object_id, "Could not fetch the activity's object")

        # end

        e ->
          error(e)
      end
    end
  end

  defp receive_activity_fetching_objects(activity, object_ids) do
    info(
      "AP - we have a list of object IDs - fetch the #{activity.data["id"]} activity's object data from URIs when we only have AP IDs: #{inspect(object_ids)}"
    )

    # info(activity, "activity")
    for object_id <- object_ids do
      with {:ok, o} <-
             fetch_final_object(object_id,
               return_tombstones: e(activity.data, "type", nil) == "Delete",
               addressed_to: delivered_to(activity)
             ) do
        o
      end
    end
    |> case do
      [{:error, something} | _] = errors ->
        error(errors, "Could not fetch object(s)")
        {:error, something}

      objects ->
        debug(objects, "fetched objects")

        receive_activity(activity, objects)
        |> debug("received activity on #{repo()}...")
    end
  end

  def receive_activity(activity, object) when is_map(object) and not is_map_key(object, :data) do
    info("AP - case #3 when the object comes to us embeded in the activity")
    receive_activity(activity, %{data: object})
  end

  # Activity: Update + Object: actor/character (local C2S — use object body directly)
  def receive_activity(
        %{local: true, data: %{"type" => "Update"}} = _activity,
        %{data: %{"type" => object_type, "id" => ap_id} = object_data} = _object
      )
      when is_in(object_type, :supported_actor_types) do
    info("AP Match#0a - update local actor from C2S body")

    with {:ok, actor} <- ActivityPub.Actor.get_cached(ap_id: ap_id),
         {:ok, actor} <-
           Bonfire.Federate.ActivityPub.Adapter.update_local_actor(actor, object_data) do
      {:ok, actor}
    end
  end

  # Activity: Update + Object: actor/character (remote — re-fetch from network)
  def receive_activity(
        %{data: %{"type" => "Update"}} = _activity,
        %{data: %{"type" => object_type, "id" => ap_id}} = _object
      )
      when is_in(object_type, :supported_actor_types) do
    info("AP Match#0b - update remote actor")

    with {:ok, actor} <- ActivityPub.Actor.get_cached(ap_id: ap_id),
         {:ok, actor} <-
           Bonfire.Federate.ActivityPub.Adapter.update_remote_actor(actor) do
      {:ok, actor}
    end
  end

  def receive_activity(
        %{
          data: %{
            "type" => activity_type
          }
        } = activity,
        %{data: %{"type" => object_type}} = object
      )
      when is_binary(activity_type) and (is_binary(object_type) or is_list(object_type)) do
    info(object_type, "AP Match#1 - with activity_type: #{activity_type} and object_type:")

    fallback_module = fallback_federation_module()

    # (the check of who may create the object is made where it is created, `create_unless_exists/5`, which every path goes through)
    with {:ok, subject} <- AdapterUtils.activity_character(activity) |> info("activity_character"),
         # a type claimed via `APActivities.handle_object_types` is kept whole, beating any module handling one of the document's OTHER types: e.g. when configure in :handle_object_types a recipe with type `["Note", "Preparation"]` is a Preparation we keep as APActivity, not a Post with the recipe discarded
         {:no_federation_module_match, _} <-
           if(handled_as_ap_activity?(object_type, fallback_module),
             do: handle_activity_with({:ok, fallback_module}, subject, activity, object),
             else: {:no_federation_module_match, "no type handled as an APActivity"}
           ),
         # an Undo, and an Accept or Reject of a `Join`, is first routed by the type of what the inner activity was done to, as {"Undo", {"Join", "Group"}}, so that modules can each take the same activity for their own kind of object (before the pair below, which groups claim for any `Join`)
         {:no_federation_module_match, _} <-
           if(inner_key = inner_object_key(activity_type, object),
             do:
               handle_activity_with(
                 Bonfire.Federate.ActivityPub.FederationModules.federation_module(
                   {activity_type, inner_key}
                 )
                 |> info("AP attempt #1.1 - with the inner activity's object type"),
                 subject,
                 activity,
                 object
               ),
             else: {:no_federation_module_match, "no inner activity with a known object"}
           ),
         {:no_federation_module_match, _} <-
           if(activity_type && object_type,
             do:
               handle_activity_with(
                 Bonfire.Federate.ActivityPub.FederationModules.federation_module(
                   {activity_type, revoked_type(activity_type, object) || object_type}
                 )
                 |> info("AP attempt #1.1a - with activity_type and object_type"),
                 subject,
                 activity,
                 object
               ),
             else: {:no_federation_module_match, "missing activity+object types"}
           ),
         # e.g. an Add/Remove targeting a known collection type (featured, …) → route by
         # {activity_type, target_collection_type} so the owning module (e.g. Pins) handles it
         {:no_federation_module_match, _} <-
           if(collection_target_type = collection_target_type(activity),
             do:
               handle_activity_with(
                 Bonfire.Federate.ActivityPub.FederationModules.federation_module(
                   {activity_type, collection_target_type}
                 )
                 |> info("AP attempt #1.1b - with activity_type and target collection type"),
                 subject,
                 activity,
                 object
               ),
             else: {:no_federation_module_match, "missing collection target type"}
           ),
         # an `Add`/`Remove` is about a collection, never a new object: when no module took it by its target, falling on to the module of the object's type would make it a copy of the object it names (eg. a post that already exists)
         :ok <- refuse_unrouted_collection_change(activity_type, activity),
         # just activity type
         {:no_federation_module_match, _} <-
           if(activity_type,
             do:
               handle_activity_with(
                 Bonfire.Federate.ActivityPub.FederationModules.federation_module(activity_type)
                 |> info("AP attempt #1.2 - with activity_type"),
                 subject,
                 activity,
                 object
               ),
             else: {:no_federation_module_match, "missing activity type"}
           ),
         # an activity that names an object we hold is no creation of it, so it is not handed to the object type's module to publish again
         :ok <- refuse_held_object_as_new(activity_type, activity, object),
         # just object type
         {:no_federation_module_match, _} <-
           if(object_type,
             do:
               handle_activity_with(
                 Bonfire.Federate.ActivityPub.FederationModules.federation_module(object_type)
                 |> info("AP attempt #1.3 - with object_type"),
                 subject,
                 activity,
                 object
               ),
             else: {:no_federation_module_match, "missing object type"}
           ) do
      receive_activity_fallback(activity, object, subject)
    else
      {:error, :not_found} ->
        if is_in(activity_type, ["Delete", "Tombstone"]) do
          # A Delete arrived for an actor (and object) we don't know locally — e.g. a
          # remote account deletion we never saw. Nothing to delete, so skip cleanly
          # rather than erroring (which the Oban worker would retry 3x). See #1784.
          debug(
            activity,
            "AP - Delete from an actor we don't know locally, skipping (nothing to delete)"
          )

          {:ok, :skip}
        else
          {:error, :not_found}
        end

      other ->
        other
    end
  end

  def receive_activity(
        %{
          data: %{
            "type" => activity_type
          }
        } = activity,
        object_or_objects
      )
      when is_binary(activity_type) do
    info("AP Match#2 - by activity_type only: #{activity_type}")

    with {:ok, subject} <- AdapterUtils.activity_character(activity),
         # For actor deletion: check if we only have an ap_id for the object, and if it matches the subject's ap_id, and if so use subject as object 
         subject_as_object =
           if(
             is_binary(object_or_objects) and
               object_or_objects ==
                 (e(activity.data, "actor", "id", nil) || e(activity.data, "actor", nil)),
             do: subject
           ),
         {:no_federation_module_match, _} <-
           handle_activity_with(
             Bonfire.Federate.ActivityPub.FederationModules.federation_module(activity_type),
             subject,
             activity,
             subject_as_object || object_or_objects
           ) do
      receive_activity_fallback(activity, subject_as_object || object_or_objects, subject)
    end
  end

  def receive_activity(
        activity,
        %{data: %{"type" => object_type}} = object
      )
      when is_binary(object_type) or is_list(object_type) do
    info(object_type, "AP Match#3 - by object_type only")

    with {:ok, subject} <- AdapterUtils.activity_character(activity),
         {:no_federation_module_match, _} <-
           handle_activity_with(
             Bonfire.Federate.ActivityPub.FederationModules.federation_module(object_type),
             subject,
             activity,
             object
           ) do
      receive_activity_fallback(activity, object, subject)
    end
  end

  def receive_activity(activity, object) do
    info("AP no match - receive_activity_fallback")

    receive_activity_fallback(activity, object)
  end

  # The collection "type" of an activity's `target` (e.g. "featured"), for dispatch-by-target, determined by which collection property on the *actor* points at the target. Works for our own ids and remote/Mastodon (`{actor}/collections/featured`) alike. `target` and `actor` were already resolved into the activity by earlier `receive_activity/1` clauses.
  defp collection_target_type(%{data: %{"target" => target} = data}) do
    with target_id when is_binary(target_id) <- AdapterUtils.collection_target_id(target) do
      # `get_cached` deliberately, never a fetch: an addressing field must not be able to make us fetch arbitrary URLs, and a collection owner we have never seen is not one we mirror anyway
      Enum.find_value(AdapterUtils.collection_owner_candidates(data), fn candidate ->
        with {:ok, %{data: actor_data}} when is_map(actor_data) <-
               ActivityPub.Actor.get_cached(ap_id: candidate) do
          # the type is the actor property whose value is the target id (e.g. "featured",
          # "keyPackages", or "attributedTo" for a community's moderators)
          Enum.find_value(actor_data, fn
            {key, value} when is_binary(value) and value == target_id -> key
            _ -> nil
          end)
        else
          _ -> nil
        end
      end)
    else
      _ -> nil
    end
  end

  defp collection_target_type(_), do: nil

  # a 4xx `Bonfire.Fail` so that the adapter cancels the job: what no cached actor advertises as a collection is not one we handle, and a retry finds the same actors. No fetch of the collection's owner is attempted (see `collection_target_type/1`: an addressing field must not make us fetch arbitrary URLs); an owner that is a real server's actor is cached by the time its activity arrives
  defp refuse_unrouted_collection_change(type, %{data: data}) when type in ["Add", "Remove"] do
    {:error,
     Bonfire.Fail.fail(
       :unknown_resource,
       "unhandled #{type}: no known actor advertises its target collection #{inspect(e(data, "target", nil))}"
     )}
  end

  defp refuse_unrouted_collection_change(_type, _activity), do: :ok

  # a 4xx `Bonfire.Fail` so that the adapter cancels the job. Only an activity whose type no module took, and that is neither a `Create` nor an `Update` (which have their own paths for an object we hold): the object type's module would create the object again under its existing id. An `Add` or `Remove` that no known collection takes is refused earlier, by `refuse_unrouted_collection_change/2`, with a reason naming its target. The object's `pointer_id` is the one it came with, so this costs no query.
  defp refuse_held_object_as_new(type, activity, object)
       when is_binary(type) and type not in ["Create", "Update"] do
    if is_binary(e(object, :pointer_id, nil)) do
      {:error,
       Bonfire.Fail.fail(
         :unknown_resource,
         "unhandled #{type}: it names #{inspect(e(object, :data, "id", nil) || e(activity, :data, "object", nil))}, which we already hold"
       )}
    else
      :ok
    end
  end

  defp refuse_held_object_as_new(_type, _activity, _object), do: :ok

  # `{type of the inner activity, type of its object}` for an `Undo`, or an `Accept` or `Reject` of a `Join`, from what we already hold (`get_cached`, never a fetch, as for `collection_target_type/1`): an object that is an actor (a group) is found as one
  defp inner_object_key(type, %{data: %{"type" => inner_type, "object" => inner_object}})
       when is_binary(inner_type) and
              (type == "Undo" or (type in ["Accept", "Reject"] and inner_type == "Join")) do
    with ap_id when is_binary(ap_id) <- ActivityPub.Object.get_ap_id(inner_object),
         type when is_binary(type) <- cached_type(ap_id) do
      {inner_type, type}
    else
      _ -> nil
    end
  end

  defp inner_object_key(_activity_type, _object), do: nil

  defp cached_type(ap_id) do
    case ActivityPub.Object.get_cached(ap_id: ap_id) do
      {:ok, %{data: %{"type" => type}}} when is_binary(type) ->
        type

      _ ->
        case ActivityPub.Actor.get_cached(ap_id: ap_id) do
          {:ok, %{data: %{"type" => type}}} when is_binary(type) -> type
          _ -> nil
        end
    end
  end

  # Whom the activity is for: as its delivery said (which knows whose inbox it came to), else as its addressing says
  defp delivered_to(activity),
    do: e(activity, :delivered_to, nil) || ActivityPub.Utils.delivered_to(activity.data)

  # `addressed_to:` (the local actors the activity is for) has the fetch signed as one of them, so its origin serves what it shows that actor
  defp fetch_final_object(object_id, opts) do
    case ActivityPub.Federator.Fetcher.get_cached_or_fetch_object(
           object_id,
           opts |> Keyword.put(:triggered_by, "Incoming.fetch_final_object")
         ) do
      # support receiving an activity when we're expecting an object (eg for a flag or a like)
      {:ok, %{data: %{"type" => "Create", "object" => actual_object_id}}}
      when is_binary(actual_object_id) and actual_object_id != object_id ->
        fetch_final_object(actual_object_id, opts)

      {:ok, %{"type" => "Create", "object" => actual_object_id}}
      when is_binary(actual_object_id) and actual_object_id != object_id ->
        fetch_final_object(actual_object_id, opts)

      {:ok, object} ->
        {:ok, object}

      other ->
        error(other)
    end
  end

  defp fallback_federation_module,
    do:
      Bonfire.Common.Config.get(
        [__MODULE__, :federation_fallback_module],
        Bonfire.Social.APActivities
      )

  # does the document declare a type listed in `APActivities`' `handle_object_types`, i.e. one we store whole as an APActivity instead of mapping onto a native type? Asks the module directly rather than the registry, which is cached and so would not see a config change
  defp handled_as_ap_activity?(object_type, fallback_module) do
    claimed =
      maybe_apply(fallback_module, :federation_module, [], fallback_return: [])
      |> List.wrap()

    Enum.any?(List.wrap(object_type), &(&1 in claimed))
  end

  defp unhandled_types(activity, object) do
    [e(activity, :data, "type", nil), e(object, :data, "type", nil)]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" / ")
  end

  defp receive_activity_fallback(activity, object, subject \\ nil) do
    module = fallback_federation_module()

    if module do
      info("AP - handling activity with fallback module")
      # module.create(actor, activity, object)
      handle_activity_with(
        {:ok, module},
        subject,
        activity,
        object
      )
    else
      # names the types so that the reason shown for the cancelled job says what was not handled; a 4xx code, so that the adapter cancels it rather than retrying what no retry will handle
      error = "unhandled activity or object type: #{unhandled_types(activity, object)}"

      no_federation_module_match("ActivityPub - ignored incoming activity - #{error}")
      info("AP activity: #{inspect(activity, pretty: true)}")
      info("AP object: #{inspect(object, pretty: true)}")
      {:error, Bonfire.Fail.fail(:unknown_resource, error)}
    end
  end

  @doc """
  Create an object without an activity
  """
  def receive_object(_creator, object_uri) when is_binary(object_uri) do
    info("AP - Create an object from AP ID")

    receive_activity(%{
      data: %{
        "object" => object_uri
      }
    })
  end

  def receive_object(creator, object) do
    info("AP - Create an object without an activity")

    # with no creator given (eg. re-ingesting a cached object not yet linked to a local one) the author is the object's own `attributedTo`, else the service character would be credited
    receive_activity(
      %{
        data: %{
          "type" => "Create",
          "actor" => creator || ActivityPub.Object.actor_id_from_data(object)
        }
      },
      object
    )
  end

  # the exists? check and the creation, which `handle_activity_with/4` runs under the AP id's lock
  defp create_unless_exists(ap_id, module, character, activity, object) do
    # whether we hold the object at all, whoever may see it
    if ap_id && Bonfire.Common.Needles.exists?(ap_id, skip_boundary_check: true) do
      warn(ap_id, "Already exists locally")

      Bonfire.Common.Needles.get(ap_id, skip_boundary_check: true)
      |> relink_existing(object, activity)
    else
      # whichever path brought the object here (any match, a fallback, a list re-dispatched), it is made only by who may make it, and as its owner when the owner vouched for it
      with :ok <- check_creator_owns_object(activity, object),
           {:ok, character} <- creator_of_object(character, activity, object) do
        create_object(ap_id, module, character, activity, object)
      end
    end
  end

  # An object we already hold is fetched again, typically once `ActivityPub.Pruner` deleted its `ap_object` row: the new row has no `pointer_id`, so every lookup keyed on it would keep missing the object. Linking it is the same work as for a new object (`link_ap_object/3`), except that nothing is created.
  # Limitations: only for a remote object whose existing local object was found (`{:ok, _}`); a local object (C2S) is left as it is, and nothing is linked when the incoming object has no `ap_object` row of its own to link.
  defp relink_existing(existing, object, activity) do
    existing_id =
      case existing do
        {:ok, found} -> id(found)
        _ -> nil
      end

    if existing_id && !e(activity, :local, false) do
      link_ap_object(object, existing_id,
        activity: activity,
        previous_pointer_id: e(object, :pointer_id, nil),
        # another row may already have this pointer
        held?: true
      )
    end

    existing
  end

  defp create_object(ap_id, module, character, activity, object) do
    local? = e(activity, :local, false)

    previous_pointer_id = e(object, :pointer_id, nil)

    # a placeholder that replies to it are threaded under (`AdapterUtils.get_or_create_placeholder/1`): it is created under that id, so they stay where they are
    placeholder_id = if !local?, do: AdapterUtils.placeholder_id(ap_id)

    pointer_id =
      placeholder_id ||
        if local? do
          debug("activity is local (prob processed via C2S)")

          # TODO: better architecture, maybe updating these instead of deleting?

          if pointer_id = AdapterUtils.pointer_id_from_url(ap_id) do
            # set pointer ID to the same one as was initially created in AP db
            pointer_id
          end
        end ||
        with published when is_binary(published) <-
               e(object, :data, "published", nil) || e(activity, :data, "published", nil),
             # dated by the same rule as its AP row (`ActivityPub.Utils.published_at/2`): one we fetched from its origin keeps its date however old, one delivered to us only within a range, so a sender cannot float or bury a post with a date it chose
             %DateTime{} = date <-
               ActivityPub.Utils.published_at(published, received_as(activity, object)) do
          DatesTimes.generate_ulid(date)
          # DatesTimes.date_from_pointer(pointer_id) |> debug("date from pointer")
        else
          _ -> nil
        end

    debug(
      "AP - handle_activity_with OK: #{module} to Create #{ap_id} as #{inspect(pointer_id)} using #{module}"
    )

    fallback_module = fallback_federation_module()

    # A local C2S activity is not federated by `ActivityPub.create/2` (which skips `maybe_federate` when `from_c2s`), so it has to be published from here, but it still needs a local object first: the `ActivityPub.Object` stored by `Object.insert` is not a pointable and never reaches a feed.
    publish_after_create? = local? and module == fallback_module

    if placeholder_id, do: prepare_placeholder_fill(placeholder_id)

    with {:ok, %{id: pointable_object_id, __struct__: type} = pointable_object} <-
           restoring_placeholder_on_raise(placeholder_id, fn ->
             Utils.maybe_apply(
               module,
               :ap_receive_activity,
               ap_receive_args(
                 module,
                 [
                   character,
                   if(not is_map(object),
                     do: Map.merge(activity, %{pointer_id: pointer_id}),
                     else: activity
                   ),
                   if(is_map(object), do: Map.merge(object, %{pointer_id: pointer_id}))
                 ],
                 activity,
                 object
               ),
               no_argument_rescue: true,
               fallback_fun: &no_federation_module_match/2
             )
           end)
           |> debug("attempted creation of object") do
      debug(
        "AP - created object with local ID #{pointable_object_id} of type #{inspect(type)} for #{ap_id}"
      )

      if placeholder_id == pointable_object_id, do: fill_placeholder(placeholder_id, type)

      link_ap_object(object, pointable_object_id,
        activity: activity,
        ap_id: ap_id,
        local?: local?,
        previous_pointer_id: previous_pointer_id
      )

      # once linked, as the check finds the authorization through the AP object
      maybe_check_quote_authorization(object, pointable_object_id)

      # tells the people here whose posts it quotes
      if !local?,
        do:
          Utils.maybe_apply(
            Bonfire.Social.Quotes,
            :ap_receive_quotes,
            [character, pointable_object],
            fallback_return: nil
          )

      maybe_apply_comments_enabled(character, object, pointable_object_id)

      if !local?,
        do: maybe_put_in_feed_of_group_not_announcing(activity, object, pointable_object)

      # replies that reached us before this object did, now that it is linked to its AP object
      Utils.maybe_apply(Bonfire.Social.Threads, :adopt_orphaned_replies, [
        pointable_object,
        object
      ])

      if publish_after_create? do
        info("Local C2S activity handled by the fallback module, federating it now")
        ActivityPub.Federator.publish(activity)
      end

      {:ok, pointable_object}
    else
      {:ok, :skipped} ->
        debug(ap_id, "AP - object skipped (no Bonfire record needed)")
        if placeholder_id, do: restore_placeholder(placeholder_id)
        {:ok, :skipped}

      # a refusal keeps its code, for `Bonfire.Federate.ActivityPub.Adapter.handle_activity/1` to end the job with
      {:error, %{__struct__: Bonfire.Fail}} = refused ->
        debug(refused, "Could not create object")
        if placeholder_id, do: restore_placeholder(placeholder_id)
        refused

      e ->
        debug(e, "Could not create object")
        if placeholder_id, do: restore_placeholder(placeholder_id)

        error(
          "Could not create object for #{ap_id}: #{Types.to_string_or_inspect(Errors.error_msg(e))}"
        )

        # throw({:error, "Could not process incoming activity"})
    end
  end

  # A group hosted elsewhere whose software never announces what its own server's users write in it (Mbin: their `Create` goes straight to the group's followers, see `Bonfire.Social.Tags.announces_own_content?/1`) gets such a post in our copy of its feed when the author's `Create` arrives, as its `Announce` would have put it there. Only the groups we already mirror, named in the object's or the activity's `audience`, `to` or `cc`, and on the author's own host, which is what makes it the group's own server's content: a post from anywhere else is announced by the group as usual.
  defp maybe_put_in_feed_of_group_not_announcing(activity, object, pointable_object) do
    activity_data = e(activity, :data, %{})
    object_data = e(object, :data, %{})
    author_host = activity_data["actor"] |> ActivityPub.Object.get_ap_id() |> host_of()

    if author_host do
      ([object_data["audience"], activity_data["audience"]] ++
         List.wrap(object_data["to"]) ++
         List.wrap(object_data["cc"]) ++
         List.wrap(activity_data["to"]) ++ List.wrap(activity_data["cc"]))
      |> Enum.map(&ActivityPub.Object.get_ap_id/1)
      |> Enum.filter(&(is_binary(&1) and host_of(&1) == author_host))
      |> Enum.uniq()
      |> Enum.map(&AdapterUtils.mirrored_group/1)
      |> Enum.reject(&is_nil/1)
      |> repo().maybe_preload(character: [:peered])
      |> Enum.reject(
        &Utils.maybe_apply(Bonfire.Social.Tags, :announces_own_content?, [&1],
          fallback_return: true
        )
      )
      |> Enum.each(
        &Utils.maybe_apply(Bonfire.Social.Tags, :put_in_mirror_feed, [&1, pointable_object],
          fallback_return: nil
        )
      )
    end
  end

  defp host_of(url) when is_binary(url), do: URI.parse(url).host
  defp host_of(_), do: nil

  # how a remote post reached us, for `ActivityPub.Utils.published_at/2`: fetched from its origin (its AP copy, or the activity's, marked so), else delivered
  # fetched from its origin, or vouched for by its author's own proof or LD signature: either way its date is the author's word, as `ActivityPub.Utils.arrival/3` has it for the AP row
  defp received_as(activity, object) do
    if Enum.any?(
         [e(object, :authenticated, nil), e(activity, :authenticated, nil)],
         &(&1 in [:fetched, :integrity_proof, :ld_signature])
       ),
       do: :fetched,
       else: :delivered
  end

  # for activities that create new objects we need to take into account the date, and save canonical url/update pointer
  # This should not be done if the object is local, i. e. local actor as the object of a follow
  # Creates the local object only if none exists yet for the AP id, else returns the existing one. Two jobs can ingest the same object at once (eg. a Note's `Create` from its author's inbox delivery, and a relay's `Announce` of it, which resolves the Note before the first job has linked it): both would pass the exists? check before either commits, and each create a Post. So the check and the creation run under a lock on the AP id, and the job that waited finds the Post the other created.
  defp handle_activity_with(
         {:ok, module},
         character,
         %{data: %{"type" => verb}} = activity,
         object
       )
       when is_atom(module) and not is_nil(module) and
              (verb in @creation_verbs or
                 is_in(verb, :supported_intransitive_types) == true) do
    ap_obj_id = e(object, :data, "id", nil)
    ap_activity_id = e(activity, :data, "id", nil)
    ap_id = ap_obj_id || ap_activity_id

    lock_id = if(ap_id, do: {__MODULE__, :ingest, ap_id})

    Utils.with_lock(lock_id, fn ->
      create_unless_exists(ap_id, module, character, activity, object)
    end)
  end

  defp handle_activity_with(
         {:ok, module},
         character,
         %{data: %{"type" => verb}} = activity,
         object
       )
       when is_atom(module) and not is_nil(module) and is_in(verb, ["Accept", "Reject"]) do
    info(
      "AP - Accept/Reject (related to another activity) handle_activity_with module: #{module}"
    )

    with {:ok, %{id: _pointable_object_id} = pointable_object} <-
           Utils.maybe_apply(
             module,
             :ap_receive_activity,
             [character, activity, object],
             no_argument_rescue: true,
             fallback_fun: &no_federation_module_match/2
           ) do
      {:ok, pointable_object}
    end
  end

  # An `Update` of a `Member` (a group changing someone's role): the member is no object to create or update here, whatever its id (which is also the id of the `Join` that made it), so the module that claimed it applies the change
  defp handle_activity_with(
         {:ok, module},
         character,
         %{data: %{"type" => "Update"}} = activity,
         %{data: %{"type" => "Member"}} = object
       )
       when is_atom(module) and not is_nil(module) do
    with {:ok, %{id: _} = changed} <-
           Utils.maybe_apply(
             module,
             :ap_receive_activity,
             [character, activity, object],
             no_argument_rescue: true,
             fallback_fun: &no_federation_module_match/2
           ) do
      {:ok, changed}
    end
  end

  # An `Update` of something with no AP row: pruned, or never seen (eg. PeerTube's `Update{Video}`, sent each time a video gets views, for a video we never fetched). The module updates what we hold for its AP id, found as the module would find a pruned post (`AdapterUtils.pointer_id_from_ap_object/1`). When we hold nothing it is a first sighting, made once under the same lock as a `Create` (`create_unless_exists/5`): before, each such `Update` made another copy, as nothing was stored for the next one to find. Made only from its owner, as an `Update` reaches here without the lib's checks on what it embeds
  defp handle_activity_with(
         {:ok, module},
         character,
         %{data: %{"type" => "Update"} = activity_data} = activity,
         %{data: %{"id" => ap_id} = object_data} = object
       )
       # an embedded object reaches here as a plain map, with no `pointer_id` key at all
       when is_atom(module) and not is_nil(module) and is_binary(ap_id) and
              (not is_map_key(object, :pointer_id) or
                 :erlang.map_get(:pointer_id, object) == nil) do
    case AdapterUtils.pointer_id_from_ap_object(object) do
      pointer_id when is_binary(pointer_id) ->
        # with its id, so the clause below handles it
        handle_activity_with(
          {:ok, module},
          character,
          activity,
          Map.put(object, :pointer_id, pointer_id)
        )

      _ ->
        if activity_data["actor"] in owner_ids(object_data) do
          Utils.with_lock({__MODULE__, :ingest, ap_id}, fn ->
            create_unless_exists(
              ap_id,
              module,
              character,
              Map.update!(activity, :data, &Map.put(&1, "type", "Create")),
              object
            )
          end)
        else
          error(ap_id, "an Update of something we do not hold, from someone other than its owner")
        end
    end
  end

  defp handle_activity_with({:ok, module}, character, activity, object)
       when is_atom(module) and not is_nil(module) do
    info(activity, "AP - handle_activity_with module: #{module}")

    # looked up before the module handles the activity: a deletion takes the object away, and with it the way to find its group. Not for an activity of ours that the group elsewhere echoes back (`local`), which only confirms what we sent
    announce_target =
      if e(activity, :local, nil) != true,
        do: AdapterUtils.group_announce_target_of_activity(activity)

    with {:ok, %struct{id: pointable_object_id} = pointable_object} <-
           Utils.maybe_apply(
             module,
             :ap_receive_activity,
             ap_receive_args(module, [character, activity, object], activity, object),
             no_argument_rescue: true,
             fallback_fun: &no_federation_module_match/2
           ) do
      # activity = ActivityPub.Object.normalize(activity)
      # ActivityPub.Object.update_existing(activity, %{pointer_id: pointable_object_id})
      # object = ActivityPub.Object.normalize(object)

      id =
        if struct not in [ActivityPub.Object, ActivityPub.Actor],
          do:
            Types.uid(pointable_object_id)
            |> debug("uiid")

      # the activity's row takes the pointer of what it made (a like, a follow, …), unless a row holds it already: what was returned may be the post or group it acts on, which keeps it on its own row, or a like or follow made by the same activity sent before. Costs one lookup by pointer
      if id && !is_in(e(activity, :data, "type", nil), ["Update", "Delete"]) do
        with activity_id when not is_nil(activity_id) <- Enums.id(activity),
             # uncached, as a miss is the usual answer and `get_cached/1` would log and remember it
             {:error, :not_found} <- ActivityPub.Object.get_uncached(pointer: id) do
          ActivityPub.Object.update_existing(activity_id, %{pointer_id: id})
        end
      end
      |> debug("pointer_id update")

      # a Like/Announce/Follow is an edge no `link_ap_object` ever links, and its AP row is what the pruner deletes: keep its AP id with the edge, for an `Undo` that names it by id alone
      save_edge_canonical_uri(activity, pointable_object)

      # Mastodon sends a quote's authorization in an Update, once the quoted author's server accepted it
      if e(activity, :data, "type", nil) == "Update",
        do: maybe_check_quote_authorization(object, id || pointable_object_id)

      # an Update can also REOPEN a thread it previously closed, which a create cannot
      maybe_apply_comments_enabled(character, object, id || pointable_object_id,
        updating: e(activity, :data, "type", nil) == "Update"
      )

      {:ok, pointable_object}
    end
    |> announce_if_accepted(announce_target, activity)
  end

  # defp handle_activity_with(_module, {:error, _}, activity, _) do
  #   no_federation_module_match("AP - could not find local character for the actor", activity)
  # end

  defp handle_activity_with(module, _actor, _activity, _object) do
    warn(module, "AP - no match in handle_activity_with")
    # error(activity, "AP - no module defined to handle_activity_with activity")
    # error(object, "AP - no module defined to handle_activity_with object")
    {:no_federation_module_match, :ignore}
  end

  # A group we host announces what happens in it (`AdapterUtils.group_announce_target_of_activity/1` says which activities and for what), whatever the object's type, so each type's module does not have to remember to. Only once the module accepted the activity: a stranger's `Update` or `Delete`, or a moderator the group refuses, is turned down and must not be announced as the group's. What "accepted" returns differs by module (a struct, a count, a status), so any `{:ok, _}` that is not a skip counts.
  defp announce_if_accepted({:ok, accepted} = result, announce_target, activity)
       when accepted not in [:skip, :skipped, :none, :ignore] do
    AdapterUtils.announce_by_group(announce_target, activity)
    result
  end

  defp announce_if_accepted(result, _announce_target, _activity), do: result

  # Which local groups an activity was addressed to is a property of the DELIVERY rather than of whatever the object turns out to be locally, so it is derived once here and handed to every handler, the same reasoning as `maybe_apply_comments_enabled/4` below. 
  # Only handlers that accept a 4th argument get it: `Utils.maybe_apply/4` picks the function by the arity of the args it is given, so passing four to a `/3` handler would find nothing and fall through to `no_federation_module_match/2` rather than degrading.
  # Takes the argument list a call site has already built (they differ: the creation path merges `pointer_id` into what it passes) and appends the derived opts to it.
  defp ap_receive_args(module, args, activity, object) do
    if Code.ensure_loaded?(module) and function_exported?(module, :ap_receive_activity, 4) do
      groups =
        (AdapterUtils.local_group_audiences(e(activity, :data, %{}), e(object, :data, %{})) ++
           List.wrap(AdapterUtils.mirrored_group(e(activity, :relayed_by, nil), create: true)))
        |> Enum.uniq_by(&Enums.id/1)
        |> debug("groups or topics this activity is addressed to or relayed by, if any")

      args ++ [[publish_in: Enums.ids(groups)]]
    else
      args
    end
  end

  # A thread's reply status can arrive ON THE OBJECT as `commentsEnabled` (the threadiverse's way of saying it, where a `Lock` activity says a change to it). Applied here rather than in each context module because it belongs to any threaded object, whatever it becomes locally: a `Post`, an `Article`, a poll `Question`, or the `Media` that a link post becomes.
  defp maybe_apply_comments_enabled(character, object, pointable_object_id, opts \\ []) do
    Utils.maybe_apply(
      Bonfire.Social.Threads,
      :ap_receive_comments_enabled,
      [{:ok, pointable_object_id}, character, e(object, :data, %{}), opts],
      fallback_return: nil
    )
  end

  # Queued here rather than in each context module, as any object can quote another
  defp maybe_check_quote_authorization(%{data: %{"quoteAuthorization" => _} = data}, pointer_id) do
    Utils.maybe_apply(Bonfire.Social.Quotes, :queue_authorization_check, [data, pointer_id],
      fallback_return: nil
    )
  end

  defp maybe_check_quote_authorization(_object, _pointer_id), do: nil

  # A deleted object reaches us as a `Tombstone`, which `Objects` handles whatever it was. A quote authorization has no local object to delete, only a quote that is no longer approved, so its deletion goes to the module for those
  defp revoked_type("Delete", %{
         data: %{"type" => "Tombstone", "formerType" => "QuoteAuthorization" = type}
       }),
       do: type

  defp revoked_type(_activity_type, _object), do: nil

  # A `Create` received from elsewhere is applied only when its actor is one of the owners of the object it creates: someone else's `Create` can not make a post that is theirs of something another actor owns. An object that names no owner (or an actor, whose `attributedTo` names its moderators) is for the rules about objects with no author, and one of ours (`local`) is not received. A mismatch needs an explicit allowance (`foreign_owner_allowed?/2`).
  defp check_creator_owns_object(%{local: true}, _object), do: :ok

  defp check_creator_owns_object(
         %{data: %{"type" => "Create"} = data} = activity,
         %{
           data: %{} = object_data
         } = object
       ) do
    owners = owner_ids(object_data)

    actors =
      data["actor"]
      |> List.wrap()
      |> Enum.map(&ActivityPub.Object.get_ap_id/1)
      |> Enum.reject(&is_nil/1)

    cond do
      owners == [] or actors == [] ->
        :ok

      object_data["type"] in ActivityPub.Config.supported_actor_types() ->
        :ok

      Enum.any?(actors, &(&1 in owners)) ->
        :ok

      foreign_owner_allowed?(activity, object) ->
        :ok

      true ->
        error(
          object_data["id"],
          "a Create by #{inspect(actors)} of an object owned by #{inspect(owners)}, so it is not applied"
        )
    end
  end

  defp check_creator_owns_object(_activity, _object), do: :ok

  # Who is credited with the object: the one that sent it, unless it is a note its owner vouched for with a proof or LD signature of its own, sent by someone else: then its owner, who made it, and never the sender, who only passed it on.
  defp creator_of_object(
         character,
         %{data: %{"type" => "Create"} = data} = activity,
         %{authenticated: authenticated, data: %{} = object_data} = object
       )
       when authenticated in [:integrity_proof, :ld_signature] do
    owners = owner_ids(object_data)

    actors =
      data["actor"]
      |> List.wrap()
      |> Enum.map(&ActivityPub.Object.get_ap_id/1)
      |> Enum.reject(&is_nil/1)

    cond do
      Map.get(activity, :local) == true or owners == [] or actors == [] ->
        {:ok, character}

      object_data["type"] in ActivityPub.Config.supported_actor_types() ->
        {:ok, character}

      Enum.any?(actors, &(&1 in owners)) ->
        {:ok, character}

      true ->
        signer = Map.get(object, :signed_by)
        owner = if signer in owners, do: signer, else: List.first(owners)

        case AdapterUtils.activity_character(owner) do
          {:ok, owner_character} -> {:ok, owner_character}
          other -> error(other, "could not find the owner of the object, who signed it")
        end
    end
  end

  defp creator_of_object(character, _activity, _object), do: {:ok, character}

  # Whether a `Create` may create an object that its actor does not own. Two cases need it, and no other: the owner vouched for the object itself, with a proof or an LD signature of its own (the library marks the object so only when the signer is its owner); and a document we fetched ourselves whose author we could not resolve, which the library attributes to our own service actor (a delivery is refused instead). A group's relay of a member's post is an `Announce`, and the `Create` inside it is the member's own.
  defp foreign_owner_allowed?(activity, object) do
    signed_by_owner?(object) or by_service_actor?(activity)
  end

  defp signed_by_owner?(%{authenticated: authenticated}),
    do: authenticated in [:integrity_proof, :ld_signature]

  defp signed_by_owner?(_object), do: false

  defp by_service_actor?(%{data: %{"actor" => actor}}) do
    with {:ok, service_actor} <- ActivityPub.Utils.service_actor() do
      ActivityPub.Object.get_ap_id(actor) == service_actor.ap_id
    else
      _ -> false
    end
  end

  defp by_service_actor?(_activity), do: false

  # who an object names as its owners: a PeerTube video names its account and its channel
  # Its `actor` too, the author the library vouched for, who may be posting for a group that `attributedTo` names
  defp owner_ids(object_data) do
    (List.wrap(object_data["attributedTo"]) ++ List.wrap(object_data["actor"]))
    |> Enum.map(&ActivityPub.Object.get_ap_id/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # Before the object is created under its placeholder's id: the object gets a `Replied` of its own in the placeholder's place, and the pointer is undeleted now rather than once it is created, as whoever is shown it as it is created (`Bonfire.Social.LivePush`, which runs in its creation) checks it exists
  defp prepare_placeholder_fill(id) do
    import Ecto.Query

    Utils.maybe_apply(Bonfire.Social.Threads, :unplace_placeholder, [id])

    from(p in Needle.Pointer, where: p.id == ^id)
    |> repo().update_all(set: [deleted_at: nil])
  end

  # a creation that raises fails as one that returns an error does, so the placeholder readied for it (by `prepare_placeholder_fill/1`) is restored before the raise goes on: left undeleted, with no row and no place in its thread, it refuses every reply and like of the post it stands for. Only the creation itself: once the placeholder is filled the pointer is the object's, and restoring it would hide the object.
  defp restoring_placeholder_on_raise(nil, fun), do: fun.()

  defp restoring_placeholder_on_raise(placeholder_id, fun) do
    fun.()
  rescue
    e ->
      restore_placeholder(placeholder_id)
      reraise e, __STACKTRACE__
  end

  @doc "Makes the placeholder `id` a placeholder again after the creation of its object failed: soft-deleted (which only hard-deletes a row of its `APActivity` type, of which it has none), and standing where it can in its thread without knowing it (as its own opener). Its object fills it when it next arrives. Doesn't check that `id` is a placeholder: on an object's pointer it hides the object."
  def restore_placeholder(id) do
    import Ecto.Query

    from(p in Needle.Pointer, where: p.id == ^id)
    |> repo().update_all(set: [deleted_at: DateTime.utc_now()])

    Utils.maybe_apply(Bonfire.Social.Threads, :place_placeholder, [id])
  end

  # the object is created under its placeholder's id, whose pointer the creation keeps as it was (Needle's insert triggers do `on conflict do nothing` on it): so it is repointed to the object's type here, and what in its thread depends on where it landed is put right
  defp fill_placeholder(id, type) do
    import Ecto.Query

    from(p in Needle.Pointer, where: p.id == ^id)
    |> repo().update_all(set: [table_id: Needle.Tables.id!(type)])

    Utils.maybe_apply(Bonfire.Social.Threads, :placeholder_filled, [id])
  end

  @doc """
  Links an INCOMING AP object to the local object created from it: the `Peered` canonical URI, and the pointer on the `ap_object` row.

  Called from two places on purpose, and it is the same work either way. `Bonfire.Social.Acts.Federate` calls it INSIDE the creation epic, so later acts in that epic can resolve the object and federate it: that is what lets a group relay a post it has just accepted, and a remote post mentioning a local category be boosted into it. `receive_object/…` calls it afterwards for everything that never runs an epic (media, unrecognised activities), where it is the only link there is.

  The second call in an ingest costs a map lookup rather than two writes: both happen in the same process, so what has already been linked is remembered there.

  Limitations: the pointer goes on the object's `ap_object` row, found by its struct id, else by its AP id (a cached lookup); the activity's row (`opts[:activity]`) gets it only when the object has no row. Only for an object we already held (`opts[:held?]`) does it check whether another row has `pointer_id`: the object's row takes it from its own `Create`'s row, and from no other. Otherwise the unique index refuses a second row, and the failed update is logged, not returned.
  """
  def link_ap_object(object, pointer_id, opts \\ [])

  def link_ap_object(_object, nil, _opts), do: nil

  def link_ap_object(object, pointer_id, opts) do
    # an activity with no object of its own (an `Arrive`) is identified by the activity's own AP id
    ap_id =
      opts[:ap_id] || e(object, :data, "id", nil) || e(object, "id", nil) ||
        e(opts[:activity], :data, "id", nil)

    # keyed on the ROW rather than the AP id: an `Update` for the same object arrives as a different `ap_object` row and still has to be linked, so keying on the id would skip it
    marker = {:ap_linked, id(object) || ap_id}

    # ⚠️ a nil object alone does NOT mean there is nothing to link: an activity with no object of its own (a `Question`) still has an `ap_object` row, which `maybe_set_pointer_on_ap_object/4` reaches through the activity. Only with neither is there nothing to do, which is how an epic creating an object with no incoming AP one (a locally composed poll) gets here
    cond do
      is_nil(object) and is_nil(opts[:activity]) ->
        debug(pointer_id, "no incoming AP object or activity to link this to")

      Process.get(marker) == pointer_id ->
        debug(ap_id, "already linked to its local object in this ingest, so nothing to do")

      true ->
        # a Peer for the instance and a Peered URI, for remote objects only
        if !opts[:local?] do
          Bonfire.Federate.ActivityPub.Peered.save_canonical_uri(pointer_id, ap_id, type: :object)
          |> debug("saved canonical uri for peered object")
        end

        # attach the local pointer to the AP object (for both local C2S and remote)
        maybe_set_pointer_on_ap_object(object, opts[:activity], pointer_id, opts)

        Process.put(marker, pointer_id)
    end
  end

  @doc """
  Ties an incoming AP object to the record just created for it, THEN tags that record (which files it into any groups among the tags, and auto-boosts them).

  For handlers that run no epic, and so get neither ordering for free. The order is the whole point: the group's auto-boost federates an `Announce` that resolves the boosted object through its AP object, so tagging first means the boost is published while nothing is linked yet, `Boosts.ap_publish_activity/3` finds no AP object, and the group relays nothing — silently, since a local boost is still created and everything looks filed from the inside.

  Epic-based handlers get the same ordering from `Bonfire.Social.Acts.Federate` (which links) running before `Bonfire.Tags.Acts.AutoBoost`.
  """
  def link_and_tag(ap_object, pointer_id, creator, tags, opts \\ []) do
    link_ap_object(ap_object, pointer_id, Keyword.put_new(opts, :local?, false))

    case List.wrap(tags) do
      [] ->
        nil

      tags ->
        # the incoming object has just been made by its creator
        Utils.maybe_apply(
          Bonfire.Tag,
          :maybe_tag,
          [creator, pointer_id, tags, true, [skip_boundary_check: true]],
          fallback_return: nil
        )

        # tagging boosts it into the group's feed; publishing it IN the group (tree parent, and the group's ACLs, so its moderators can moderate it) is what the Tag act and `SetBoundaries` do for anything that runs an epic, which this object did not
        Utils.maybe_apply(
          Bonfire.Classify,
          :publish_existing_in,
          [pointer_id, creator, tags],
          fallback_return: nil
        )
    end
  end

  # The pointer goes on the object's own row. An object given as bare data, with no row id (eg. a `Create` handed over again with its object embedded, see `Transformer.handle_incoming/2`), has its row found by its AP id: the activity's row must not take the pointer of an object that has a row, as only one row can hold it
  defp maybe_set_pointer_on_ap_object(object, activity, pointer_id, opts) do
    row = if !id(object), do: object_row(object)
    own_row_id = id(object) || id(row)
    object_id = own_row_id || id(activity)
    previous_pointer_id = opts[:previous_pointer_id] || e(row, :pointer_id, nil)

    if object_id &&
         (is_nil(previous_pointer_id) or
            previous_pointer_id != pointer_id) do
      # uncached, as a miss is a usual answer and `get_cached/1` would log and remember it
      case opts[:held?] && ActivityPub.Object.get_uncached(pointer: pointer_id) do
        {:ok, %{id: holder_id} = holder} when holder_id != object_id ->
          if own_row_id && create_of?(holder, object),
            do: move_pointer(holder, own_row_id, pointer_id),
            else:
              warn(
                holder_id,
                "another AP object holds pointer #{pointer_id}, so it is left there"
              )

        _ ->
          ActivityPub.Object.update_existing(object_id, %{
            pointer_id: pointer_id
          })
          |> debug("pointer_id update")
      end
    end
  end

  # whether this row is the `Create` of this very object, which holds its pointer while the object has no row
  defp create_of?(%{data: %{"type" => "Create", "object" => created}}, object) do
    ap_id = ActivityPub.Object.get_ap_id(object)
    is_binary(ap_id) and ActivityPub.Object.get_ap_id(created) == ap_id
  end

  defp create_of?(_holder, _object), do: false

  # both updates or neither, so the pointer is never lost
  defp move_pointer(holder, row_id, pointer_id) do
    repo().transact_with(fn ->
      with {:ok, cleared} <-
             ActivityPub.Object.do_update_existing(holder, %{pointer_id: nil}),
           {:ok, linked} <-
             ActivityPub.Object.update_existing(row_id, %{pointer_id: pointer_id}) do
        {:ok, {cleared, linked}}
      end
    end)
    |> case do
      {:ok, _} = moved ->
        moved

      e ->
        # the cache may have been refreshed with what was then rolled back
        ActivityPub.Object.invalidate_cache(holder)
        error(e, "could not move the pointer to the object's row")
    end
  end

  defp object_row(object) do
    with ap_id when is_binary(ap_id) <- e(object, :data, "id", nil),
         {:ok, row} <- ActivityPub.Object.get_cached(ap_id: ap_id) do
      row
    else
      _ -> nil
    end
  end

  def no_federation_module_match(error, attrs \\ nil) do
    error(
      attrs,
      "ActivityPub - Unable to process incoming federated activity - #{error}"
    )

    {:no_federation_module_match, {error, attrs}}
  end
end
