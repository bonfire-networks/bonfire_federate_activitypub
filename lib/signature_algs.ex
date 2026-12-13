defmodule Bonfire.Federate.ActivityPub.SignatureAlgs do
  @moduledoc """
  Reads and saves the HTTP signature algorithms an admin orders in the instance settings, as two lists: those used, most preferred first, and those not used. They are saved as changes to ActivityPub's built-in order (`http_signature_algs: [prefer: …, disabled: …]`, see `ActivityPub.Safety.HTTP.Signatures.signature_algs/1`), so what a later release adds to that order still takes its place.
  """
  use Bonfire.Common.Utils
  alias ActivityPub.Safety.HTTP.Signatures, as: SignaturesAdapter
  alias Bonfire.Common.Settings
  alias Bonfire.Common.Localise.Gettext.Helpers, as: Localise

  # read by the activity_pub library (`ActivityPub.Config.signed_fetch_required/0`, from the app env), which declares nothing, so declared here, with the instance's other signature settings. `true` stays the default (in `config/activity_pub.exs`), as it is what having it on meant before it was a choice
  Settings.declare_key([:activity_pub, :reject_unsigned],
    name: l("Require authentication from federated servers"),
    description:
      l(
        "Enables stricter enforcement of users' boundaries and blocks, as well as instance-wide blocks. Please note that this may reduce performance, reach, and/or compatibility with some federated apps, and does not fully prevent public posts and profiles from being fetched by third parties. Except public profiles: other servers can still look up public groups and people without signing in, so servers that don't sign their requests can find them and receive their posts, but everything else needs authentication. Everything: servers that don't sign their requests (eg. Lemmy before version 1.0) can't reach this instance at all."
      ),
    scopes: [:instance],
    type: {:enum, [false, true, :all]},
    labels: %{
      false => l("Not required"),
      true => l("Required, except for public profiles"),
      all: l("Required for everything")
    },
    default: true
  )

  # the labels in config, listed at compile time so `mix gettext.extract` finds them for `labels/0`, which translates them in this extension's domain
  Localise.localise_strings(
    :activity_pub
    |> Application.get_env(:http_signature_algs, [])
    |> get_in([:labels])
    |> Kernel.||(%{})
    |> Map.values(),
    Bonfire.Federate.ActivityPub.SignatureAlgs
  )

  @doc "What to call each algorithm, by algorithm, translated: from `http_signature_algs: [labels: …]` in the ActivityPub config."
  def labels do
    :activity_pub
    |> Application.get_env(:http_signature_algs, [])
    |> get_in([:labels])
    |> Kernel.||(%{})
    |> Map.new(fn {alg, label} -> {alg, Localise.localise_dynamic(label, __MODULE__)} end)
  end

  @doc "The algorithms this node can sign with, as `[used, not_used]`: used in the order they're preferred in."
  def load(_scope, _context) do
    supported = SignaturesAdapter.supported_signature_algs()
    used = Enum.filter(SignaturesAdapter.signature_algs(), &(&1 in supported))
    [used, supported -- used]
  end

  @doc """
  Saves `[used, not_used]` as the shortest `prefer` that gives the used order back, and the unused ones as `disabled`, in one write. It also clears a `pq_signature_level` set before (from the select this replaces), as a set level is preferred right after `prefer` and would undo moving that level down.
  """
  def save([used, not_used], scope, context) do
    Settings.put_raw(
      [:activity_pub],
      %{
        http_signature_algs: %{prefer: SignaturesAdapter.prefer_for(used), disabled: not_used},
        pq_signature_level: nil
      },
      scope: scope,
      current_user: current_user(context)
    )
  end
end
