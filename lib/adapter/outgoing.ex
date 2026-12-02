# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Federate.ActivityPub.Outgoing do
  use Arrows
  import Untangle
  import Bonfire.Federate.ActivityPub
  use Bonfire.Common.E
  use Bonfire.Common.Config
  import ActivityPub.Config, only: [is_in: 2]
  alias Bonfire.Federate.ActivityPub.AdapterUtils
  alias Bonfire.Federate.ActivityPub.BoundariesMRF
  alias Bonfire.Common
  alias Common.Utils
  alias Common.Enums
  alias Common.Extend
  alias Common.Types

  # defines default types that can be federated as AP Actors (overriden by config)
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

  def maybe_federate(subject, verb, thing, opts \\ []) do
    verb = verb || :create

    thing = AdapterUtils.preload_peered(thing)
    thing_local? = AdapterUtils.is_local?(thing)

    subject = AdapterUtils.preload_peered(subject)

    subject_local? =
      if is_nil(subject) or Enums.id(thing) == Enums.id(subject),
        do: thing_local?,
        else: AdapterUtils.is_local?(subject)

    federate_outgoing? =
      federate_outgoing?(subject, opts)
      |> debug("federate_outgoing?")

    if (federate_outgoing? == true or
          (opts[:manually_fetching?] == true and federate_outgoing? != false)) and
         ((is_nil(subject) and thing_local?) or
            subject_local?) do
      maybe_prepare_and_queue(subject, verb, thing, opts)
      |> debug("prepare_and_queued")
    else
      debug(
        thing,
        "Skip (re)federating out '#{verb}' activity | federate_outgoing?=#{federate_outgoing?} | by actor '#{Types.uid(subject)}' local?=#{subject_local?} | object '#{Types.uid(thing)}' local?=#{thing_local?}"
      )

      :ignore
    end
  end

  def federate_outgoing?(subject \\ nil, opts \\ []) do
    # settings check first: it's config + at most one Settings read, while the boundary check costs an is_local? classification + a grants query per local subject
    case Bonfire.Federate.ActivityPub.federating?(subject) do
      false ->
        false

      mode ->
        # an actor only federates when its own boundaries grant the activity_pub circle (eg. groups/topics with nonfederated visibility deny it)
        # opts are threaded on so a caller that already established authorisation can say so, notably a DELETE, where the character's grants are deliberately torn down before we announce it with NO subject there is no character to gate on, so fall back to the instance-level status: this check is an ADDITIONAL restriction, not a requirement that a subject exist
        if is_nil(subject) or AdapterUtils.character_ap_readable?(subject, opts),
          do: mode,
          else: false
    end

    # and Bonfire.Common.Extend.module_enabled?(
    #   Bonfire.Federate.ActivityPub.Outgoing,
    #   subject
    # )
    # ^ TODO: to disabled only outgoing federation
  end

  # The AP object stored for a local object made from one (a C2S post). Its `pointer_id` is set only after the epic that makes the object has returned (`Incoming.link_ap_object/3`), so a lookup by pointer misses while the object is being federated, and a second `Create` was built that collided with the stored one. The epic hands the AP object over (`ap_object:`), and its id is the one the object's id was made from (`AdapterUtils.pointer_id_from_url/1`): another flow may put a different AP object there, which is left alone.
  # A client (C2S) that says nothing about who may interact gets the same `interactionPolicy` and `commentsEnabled` a post made here would carry, read off the boundary the object was given, so other servers do not assume their own defaults. Only the keys the client left out: what it said is kept. Written to the stored object, so a later fetch returns what was sent, and its proof is signed again over it (`ActivityPub.Object` renews a local object's signed original when its data changes).
  defp maybe_fill_interaction_policy(
         activity,
         subject,
         local_object,
         %ActivityPub.Object{local: true, data: %{"id" => ap_id} = data} = ap_object,
         opts
       ) do
    # a policy of `canAttend` alone (which a module may have added for an event) says nothing of what we state here, so the rest is still filled in beside it
    missing =
      Enum.reject(["interactionPolicy", "commentsEnabled"], fn
        "interactionPolicy" -> policy_stated?(data["interactionPolicy"])
        key -> Map.has_key?(data, key)
      end)

    case missing do
      [] ->
        activity

      missing ->
        fill =
          AdapterUtils.ap_prepare_outgoing_interaction_policy(
            subject,
            local_object,
            # the author as the client's document names them
            Keyword.put(opts, :actor_id, data["attributedTo"] || activity.data["actor"])
          )
          |> Map.take(missing)
          |> Map.update(
            "interactionPolicy",
            nil,
            &Map.merge(&1, data["interactionPolicy"] || %{})
          )
          |> Enum.reject(fn {_key, value} -> is_nil(value) end)
          |> Map.new()

        with true <- fill != %{},
             {:ok, _} <-
               ActivityPub.Object.update_existing(ap_object.id, %{data: Map.merge(data, fill)}) do
          # loaded again, as the activity is sent with its object as now stored
          ActivityPub.Object.get_activity_for_object_ap_id(ap_id) || activity
        else
          _ -> activity
        end
    end
  end

  defp maybe_fill_interaction_policy(activity, _subject, _local_object, _ap_object, _opts),
    do: activity

  defp policy_stated?(%{} = policy), do: Map.drop(policy, ["canAttend"]) != %{}
  defp policy_stated?(nil), do: false
  defp policy_stated?(_), do: true

  defp existing_ap_object(local_object, opts) do
    local_id = Enums.id(local_object)

    case opts[:ap_object] do
      %{data: %{"id" => ap_id}} = ap_object when is_binary(ap_id) ->
        if AdapterUtils.pointer_id_from_url(ap_id) == local_id,
          do: {:ok, ap_object},
          else: ActivityPub.Object.get_cached(pointer: local_id)

      _ ->
        ActivityPub.Object.get_cached(pointer: local_id)
    end
  end

  defp maybe_prepare_and_queue(subject, verb, thing, opts)

  defp maybe_prepare_and_queue(_subject, verb, %{__struct__: type, id: _id} = character, _opts)
       when verb in [:update, :edit] and type in @types_characters do
    # Works for Users, Collections, Communities (not MN.ActivityPub.Actor)
    push_actor_update(character)
  end

  defp maybe_prepare_and_queue(subject, :delete, %{__struct__: type} = thing, opts) do
    # taking back a boost, like, follow or label is an `Undo`, which only its own module knows how to build
    if type in Config.get_ext(:bonfire_federate_activitypub, :undo_on_delete_types, [
         Bonfire.Data.Social.Boost,
         Bonfire.Data.Social.Like,
         Bonfire.Data.Social.Follow,
         Bonfire.Label
       ]),
       do: prepare_and_queue(subject, :delete, thing, type, opts) |> group_announces(),
       else: maybe_push_delete(subject, thing, opts)
  end

  defp maybe_prepare_and_queue(subject, :delete, thing, opts),
    do: maybe_push_delete(subject, thing, opts)

  defp maybe_prepare_and_queue(subject, :create, %{__struct__: struct_type} = local_object, opts) do
    if c2s_activity = opts[:from_c2s_activity] do
      # C2S: federate the original AP activity directly instead of re-creating a new object
      debug(c2s_activity, "Federating original C2S AP activity directly")
      ActivityPub.Federator.publish(c2s_activity)
    else
      # Check if there's already an AP object for this local object (e.g. from C2S),
      # and if so federate the original data directly instead of re-creating it
      with {:ok, existing_ap_object} <- existing_ap_object(local_object, opts),
           %ActivityPub.Object{} = existing_activity <-
             ActivityPub.Object.get_activity_for_object_ap_id(existing_ap_object.data["id"]) do
        debug(
          existing_ap_object,
          "Federating existing AP activity with original data (e.g. from C2S)"
        )

        # ActivityPub.Federator.publish(existing_activity)
        existing_activity
        |> maybe_fill_interaction_policy(subject, local_object, existing_ap_object, opts)
        |> ActivityPub.Federator.publish()
      else
        _ ->
          object_type = Types.object_type_schema(local_object) || struct_type
          prepare_and_queue(subject, :create, local_object, object_type, opts)
      end
    end
  end

  defp maybe_prepare_and_queue(subject, verb, local_object, opts) do
    object_type =
      case local_object do
        %{__struct__: struct_type} -> Types.object_type_schema(local_object) || struct_type
        _ -> nil
      end

    prepare_and_queue(subject, verb, local_object, object_type, opts)
    |> group_announces()
  end

  defp maybe_push_delete(subject, thing, opts) do
    # the schema, which is what each clause matches on: without `only_schemas` a group is `:group`, so it was deleted as a post rather than as an actor (no tombstone of its own, and a relay of its own deletion through itself)
    schema = if not is_nil(thing), do: Types.object_type_schema(thing)

    # Looked up BEFORE the deletion, which takes the object and with it the way to find its group. An actor (a group itself included) is not announced by a group: it is not something that was posted in one.
    announce_target =
      if not is_nil(schema) and schema not in @types_characters,
        do: AdapterUtils.group_announce_target(thing)

    case not is_nil(thing) and
           push_delete(schema, subject, thing, opts)
           |> debug("result of push_delete") do
      {:ok, del} ->
        {:ok, del}

      # temp workaround
      [ok: del] ->
        {:ok, del}

      # a push that failed (e.g. a recipient inbox returned an HTTP error) comes back
      # list-wrapped like the `[ok: del]` case — handle it so a failed delivery degrades
      # to a logged error instead of crashing the (linked) federation task
      [error: reason] ->
        error(reason, "Failed to delete")

      [] ->
        debug("No delete activity was pushed")
        :ignore

      false ->
        debug("No thing to delete")
        :ignore

      :ignore ->
        debug("Ignored delete outgoing federation")
        :ignore

      {:ignore, reason} ->
        debug(reason, "Ignored delete outgoing federation")
        :ignore

      {:error, reason} ->
        error(reason, "Failed to delete")
    end
    |> group_announces(announce_target)
  end

  # What happens in a group we host is announced by the group to its followers, who only know about it through the group's announcement of it: an edit, a like and its undoing, a lock and its undoing, a ban from the group, a deletion. Done here, once the publisher of whatever type built the activity, so no type's module has to remember to (`AdapterUtils.group_announce_target_of_activity/1` says which activities and for what). A `Create` is announced by the group's auto-boost.
  defp group_announces({:ok, activity} = result) do
    group_announces(result, AdapterUtils.group_announce_target_of_activity(activity))
  end

  defp group_announces(result), do: result

  # With the target already found: a deletion removes the object, so it is looked up beforehand
  defp group_announces({:ok, activity} = result, announce_target) do
    AdapterUtils.announce_by_group(announce_target, activity)

    result
  end

  defp group_announces(result, _announce_target), do: result

  defp prepare_and_queue(subject, verb, local_object, object_type, opts)
       when not is_nil(object_type) do
    case opts[:federation_module] ||
           Bonfire.Federate.ActivityPub.FederationModules.federation_module({verb, object_type})
           |> from_ok() do
      module when is_atom(module) and not is_nil(module) ->
        info(
          module,
          "Federate.ActivityPub - delegating to module to handle verb '#{verb}' for object type #{object_type}"
        )

        cond do
          !Extend.module_enabled?(module) ->
            preparation_error(
              "Federation module #{module} was disabled, for verb {#{inspect(verb)}, #{object_type}}",
              verb,
              local_object
            )

          function_exported?(module, :ap_publish_activity, 4) ->
            Utils.maybe_apply(
              module,
              :ap_publish_activity,
              [subject, verb, local_object, opts],
              current_user: subject,
              fallback_fun: &preparation_error/2,
              on_error: :err,
              force_module: true
            )

          function_exported?(module, :ap_publish_activity, 3) ->
            Utils.maybe_apply(
              module,
              :ap_publish_activity,
              [subject, verb, local_object],
              current_user: subject,
              fallback_fun: &preparation_error/2,
              on_error: :err,
              force_module: true
            )

          true ->
            Utils.maybe_apply(
              module,
              :ap_publish_activity,
              [verb, local_object],
              current_user: subject,
              fallback_fun: &preparation_error/2,
              on_error: :err,
              force_module: true
            )
        end
        |> debug("donz")
        |> case do
          {:ok, activity} ->
            {:ok, activity}

          {:ok, activity, object} ->
            {:ok, activity, object}

          :ignore ->
            debug("Ignored outgoing federation")
            :ignore

          {:ignore, reason} ->
            debug(reason, "Ignored outgoing federation")
            :ignore

          e ->
            warn(
              e,
              "Unexpected result from federation preparation function `#{module}.ap_publish_activity` when trying to handle verb '#{verb}' for object type #{object_type}"
            )

            e
        end

      _ ->
        # TODO: fallback to creating a Note for unknown types that have a post content, Profile or Named?

        preparation_error(
          "No FederationModules or SchemaModules were defined for verb {#{inspect(verb)}, #{object_type}}",
          verb,
          local_object
        )
    end
  end

  defp prepare_and_queue(_subject, verb, object, _, _) do
    err("Unrecognised object for AP publisher", [verb, object])
  end

  def preparation_error(error, [_subject, verb, object]) do
    preparation_error(error, verb, object)
  end

  def preparation_error(error, object) do
    msg = "Federate.ActivityPub - Unable to federate out - #{error}..."
    err(object, msg)

    :ignore
  end

  def preparation_error(error, verb, %{__struct__: object_type, id: id} = object) do
    msg =
      "Federate.ActivityPub - Unable to federate out - #{error}... object ID: #{id} - with verb: #{verb} ; object type: #{object_type}"

    if is_in(verb, ["Delete", "Update"]) do
      error(
        object,
        msg
      )
    else
      err(
        object,
        msg
      )
    end

    :ignore
  end

  def preparation_error(error, verb, object) do
    msg = "Federate.ActivityPub - Unable to federate out - #{error} - with verb: #{verb}}"

    if is_in(verb, ["Delete", "Update"]),
      do:
        error(
          object,
          msg
        ),
      else:
        err(
          object,
          msg
        )

    :ignore
  end

  defp push_delete(Bonfire.Data.Identity.Account, _subject, _, _opts) do
    debug("do not federate deletion of account, since that's an internal construct")
    :ignore
  end

  defp push_delete(Bonfire.Data.Identity.User, _subject, %{} = user, opts) do
    # TODO: is this broken?
    with %{} = actor <-
           (opts[:ap_object] || AdapterUtils.character_to_actor(user))
           |> debug("delete_user_actor") do
      ActivityPub.delete(
        actor,
        true,
        opts ++ [bcc: AdapterUtils.ids_or_object_ids(opts[:ap_bcc])]
      )
    end
  end

  defp push_delete(type, subject, character, opts)
       when type in @types_characters do
    # For Topics, Groups, and other non-user actors
    with %{} = actor <-
           (opts[:ap_object] || AdapterUtils.character_to_actor(character))
           |> debug("delete_actor") do
      ActivityPub.delete(
        actor,
        true,
        opts ++
          [
            subject: AdapterUtils.the_ap_id(ActivityPub.Actor.get_cached!(pointer: subject)),
            bcc: AdapterUtils.ids_or_object_ids(opts[:ap_bcc])
          ]
      )
    else
      e ->
        preparation_error("Could not find the AP actor to delete", "Delete", e)
        :ignore
    end
  end

  # delete anything else
  defp push_delete(_other, subject, %{id: id} = thing, opts) do
    with %{} = subject <- ActivityPub.Actor.get_cached!(pointer: subject),
         %{} = object <-
           (opts[:ap_object] ||
              ActivityPub.Object.get_cached!(pointer: id))
           |> debug("delete_object") do
      ActivityPub.delete(
        object,
        true,
        opts ++
          [
            subject: AdapterUtils.the_ap_id(subject),
            bcc: AdapterUtils.ids_or_object_ids(opts[:ap_bcc])
          ]
      )
    else
      e ->
        preparation_error("Could not find the AP object to delete", "Delete", e)
        :ignore
    end
  end

  @doc """
  Tells other instances that a deleted local actor is back (eg. an unarchived group): turns its tombstone back into the actor, sends an `Undo` of its `Delete` from `subject` (whoever restored it, as Lemmy expects a moderator to), then an actor `Update`, for software that doesn't read an `Undo` of a deletion.
  """
  def push_undelete(subject, character) do
    with %ActivityPub.Actor{} = actor <- AdapterUtils.character_to_actor(character),
         {:ok, actor} <- ActivityPub.Actor.undo_tombstone(actor),
         {:ok, subject_actor} <- ActivityPub.Actor.get_cached(pointer: subject),
         {:ok, undo} <- ActivityPub.undelete(%{actor: subject_actor, object: actor}) do
      push_actor_update(character)
      {:ok, undo}
    else
      e ->
        preparation_error("Could not federate the restoring of an actor", "Undo", e)
        :ignore
    end
  end

  def push_actor_update(%ActivityPub.Actor{} = actor) do
    with %{} = actor_object <-
           ActivityPub.Web.ActorView.render("actor.json", %{actor: actor}),
         params <- %{
           to: [AdapterUtils.public_uri()],
           cc: [actor.data["followers"]],
           object: actor_object,
           actor: actor,
           local: true
         } do
      ActivityPub.update(params)
    else
      e ->
        preparation_error("Error while attempting to federate the update", "Update", e)
    end
  end

  def push_actor_update(%{__struct__: type, id: id} = character)
      when type in @types_characters do
    # gate on the character being pushed (not the editor, which `maybe_federate` already checked): its own settings (eg. user_federating) AND its boundaries (eg. nonfederated group visibility)
    if federate_outgoing?(character) == true do
      actor =
        case ActivityPub.Actor.get_cached(pointer: id) do
          {:ok, actor} ->
            ActivityPub.Actor.set_cache(actor)
            actor

          _ ->
            # Fallback for actors with no ap_objects row yet (e.g. service character)
            AdapterUtils.character_to_actor(character)
        end

      push_actor_update(actor)
    else
      debug(
        id,
        "Skip pushing actor update: federation is disabled for this character (by settings or boundaries)"
      )

      :ignore
    end
  end

  def push_actor_update(user_id) when is_binary(user_id) do
    with {:ok, user} <- Bonfire.Me.Users.by_id(user_id) do
      push_actor_update(user)
    end
  end

  def push_actor_update(nil) do
    AdapterUtils.get_or_create_service_character()
    |> push_actor_update()
  end

  @doc """
  Accepts an incoming activity on behalf of `accepter`, addressed back to whoever sent it.

  Answers in the verb we were sent, by handing the received activity straight to `ActivityPub.accept/1`: a `Join` is answered with `Accept{Join}` and a `Follow` with `Accept{Follow}`, so a peer hears back in the vocabulary it used rather than ours.

  Non-fatal, which every caller relies on: whatever the activity asked for is already recorded by the time this runs, and in allowlist-only or archipelago mode delivering the reply to a non-allowlisted remote is legitimately filtered out. A failure is warned and returned, never raised.
  """
  def send_accept(accepter, activity, opts \\ []) do
    with {:ok, actor} <- accepter_actor(accepter),
         {:ok, accept} <-
           ActivityPub.accept(%{
             actor: actor,
             # addressed to the sender, unless the caller says more (a group telling its other members too: `to` and `bcc`)
             to: opts[:to] || [e(activity, :data, "actor", nil) || e(activity, "actor", nil)],
             bcc: opts[:bcc],
             object: activity_to_accept(activity),
             local: true
           }) do
      {:ok, accept}
    else
      e ->
        warn(e, "Could not accept the activity (what it asked for was still recorded)")
        {:error, e}
    end
  end

  @doc "A group we host refusing a moderation activity (a `Lock`, a ban's `Block`, a removal's `Delete`) from someone elsewhere tells them, with a `Reject` of it from the group, so their instance takes back what it applied on their side (`Bonfire.Social.Moderations.refuse_applied/3` there). Nothing for a group we only mirror, whose origin answers, nor for an activity of our own."
  def send_reject(%{} = subject, %{local: false, data: data} = activity) do
    with {:ok, %{local: true} = actor} <- ActivityPub.Actor.get_cached(pointer: subject),
         {:ok, reject} <-
           ActivityPub.reject(%{
             actor: actor,
             to: [data["actor"]],
             object: data,
             local: true
           }) do
      {:ok, reject}
    else
      {:ok, %ActivityPub.Actor{}} ->
        nil

      e ->
        warn(e, "Could not send the Reject (the refusal itself stands)")
        {:error, e}
    end
  end

  def send_reject(_subject, _activity), do: nil

  defp accepter_actor(%ActivityPub.Actor{} = actor), do: {:ok, actor}
  defp accepter_actor(accepter), do: ActivityPub.Actor.get_cached(pointer: accepter)

  # prefer the already-resolved activity, so `accept` doesn't have to look it up by ap_id, which can miss (eg. in allowlist-only or archipelago mode) and return nil
  defp activity_to_accept(%ActivityPub.Object{} = activity), do: activity
  defp activity_to_accept(%{data: data}) when is_map(data), do: data
  defp activity_to_accept(data), do: data

  def push_now!(activity) do
    activity = ap_activity!(activity)

    # ActivityPub.Federator.perform(:publish, ap_activity!(activity))

    case Oban.Testing.perform_job(
           ActivityPub.Federator.Workers.PublisherWorker,
           %{"op" => "publish", "activity_id" => Enums.id(activity), "repo" => repo()},
           repo: repo()
         ) do
      {:ok, activity} -> {:ok, activity}
      :ok -> {:ok, activity}
    end

    # NOTE: the above is not needed IF running Oban in :inline testing mode
    # case activity do
    #   %{__struct__: ActivityPub.Object} = object -> {:ok, object}
    #   %{__struct__: ActivityPub.Actor} = actor -> {:ok, actor}
    # end
  end

  def ap_activity!(%{activity: %{federate_activity_pub: activity}}) when not is_nil(activity) do
    ap_activity!(activity)
  end

  def ap_activity!(%{federate_activity_pub: activity}) when not is_nil(activity) do
    ap_activity!(activity)
  end

  def ap_activity!(%{data: _} = activity) do
    activity
  end

  def ap_activity!({:ok, activity}) do
    ap_activity!(activity)
  end

  def ap_activity!({:ok, activity, _object}) do
    ap_activity!(activity)
  end

  def ap_activity!(other) do
    err(other, "Could not extract AP activity")
  end
end
