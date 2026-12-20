defmodule Bonfire.Federate.ActivityPub.DataMigrations.HalfFilledPlaceholders do
  @moduledoc """
  Makes placeholders that were readied to be filled, and whose post was then never created, placeholders again. Before the fill was undone on a raise (`Bonfire.Federate.ActivityPub.Incoming`), a creation that raised left the placeholder's pointer undeleted, with no row and no place in its thread. On bonfire.cafe (9 of them in December) every like and reply to such a post was then refused.

  Selects pointers of the generic `APActivity` type that aren't deleted, have a `Peered` URL, and have no `APActivity` row. A placeholder is the only thing made that way (`Bonfire.Federate.ActivityPub.AdapterUtils.get_or_create_placeholder/2`). Each is soft-deleted and put back in a thread of its own (`Bonfire.Federate.ActivityPub.Incoming.restore_placeholder/1`), so the next delivery of its post fills it. A post that never comes again stays a placeholder: nothing lists it, and the replies that wait under it stay there.

  Safe to re-run: a restored placeholder is deleted, so it isn't selected again.
  """

  import Ecto.Query
  use Bonfire.Common.Utils
  alias EctoSparkles.DataMigration
  use DataMigration

  @impl DataMigration
  def base_query do
    from(p in Needle.Pointer,
      as: :pointer,
      where:
        # from the schema, not `Needle.Tables.id!/1`, whose cache isn't loaded yet when migrations run at startup
        p.table_id == ^Bonfire.Data.Social.APActivity.__pointers__(:table_id) and
          is_nil(p.deleted_at) and
          exists(
            from(pe in Bonfire.Data.ActivityPub.Peered, where: pe.id == parent_as(:pointer).id)
          ) and
          not exists(
            from(a in Bonfire.Data.Social.APActivity, where: a.id == parent_as(:pointer).id)
          ),
      select: %{id: p.id}
    )
  end

  @impl DataMigration
  def config do
    %DataMigration.Config{
      async: true,
      batch_size: 100,
      throttle_ms: 1_000,
      repo: Bonfire.Common.Repo,
      # pointer ids are ULIDs
      first_id: "00000000000000000000000000"
    }
  end

  @impl DataMigration
  def migrate(placeholders), do: migrate(placeholders, [])

  # `opts[:repo]` is the repo the migration runs on (the migration passes its own `repo/0`), else the normal one
  @impl DataMigration
  def migrate(placeholders, opts) do
    # the contexts reached from here find their repo through `repo()`, which reads this process: the runner's task when async, which does not inherit the migration's
    if opts[:repo], do: Process.put(:ecto_repo_module, opts[:repo])

    Enum.each(placeholders, fn %{id: id} = placeholder ->
      try do
        Bonfire.Federate.ActivityPub.Incoming.restore_placeholder(id)
      rescue
        e -> error(e, "Could not restore the placeholder #{inspect(placeholder)}, going on")
      end
    end)
  end
end
