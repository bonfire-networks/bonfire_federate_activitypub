defmodule Bonfire.Federate.ActivityPub.Repo.Migrations.CreateInstanceBot do
  @moduledoc false
  use Ecto.Migration

  # The instance bot (`@Instance_Bot`, which signs our fetches) exists from the upgrade on: reports are delivered to it, also before its first fetch. `@Federation_Bot`, an earlier bot, stays an account.
  def up do
    Bonfire.Federate.ActivityPub.AdapterUtils.get_or_create_service_character()
  end

  def down, do: nil
end
