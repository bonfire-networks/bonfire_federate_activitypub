defmodule Bonfire.Federate.ActivityPub.Repo.Migrations.HalfFilledPlaceholders do
  use Ecto.Migration

  # placeholders left undeleted, with no row and no place in their thread, by a creation of their post that raised: every like and reply to that post was refused
  def up() do
    # the migration's own repo, so the repair acts on the database being migrated
    EctoSparkles.DataMigration.Runner.run(
      Bonfire.Federate.ActivityPub.DataMigrations.HalfFilledPlaceholders,
      repo: repo()
    )
  end

  def down, do: :ok
end
