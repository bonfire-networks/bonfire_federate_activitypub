defmodule Bonfire.Federate.ActivityPub.Web.RejectUnsignedSettingLive do
  @moduledoc "Whether other servers must sign their requests to this instance: not at all, for all but public profiles, or for everything. On the federation extension's instance settings page."
  use Bonfire.UI.Common.Web, :stateless_component

  # `true` is the default in `config/activity_pub.exs`, and `default_value` is only what the select shows when nothing is set
  declare_settings(:select, l("Require authentication from federated servers"),
    id: "reject_unsigned",
    label_name: l("Require authentication from federated servers"),
    keys: [:activity_pub, :reject_unsigned],
    options: [
      false: l("Not required"),
      true: l("Required, except for public profiles"),
      all: l("Required for everything")
    ],
    default_value: true,
    icon: "ph:lock-key-duotone",
    description:
      l(
        "Enables stricter enforcement of users' boundaries and blocks, as well as instance-wide blocks. Please note that this may reduce performance, reach, and/or compatibility with some federated apps, and does not fully prevent public posts and profiles from being fetched by third parties. Except public profiles: other servers can still look up public groups and people without signing in, so servers that don't sign their requests can find them and receive their posts, but everything else needs authentication. Everything: servers that don't sign their requests (eg. Lemmy before version 1.0) can't reach this instance at all."
      ),
    scope: :instance
  )
end
