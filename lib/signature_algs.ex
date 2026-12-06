defmodule Bonfire.Federate.ActivityPub.SignatureAlgs do
  @moduledoc """
  Reads and saves the HTTP signature algorithms an admin orders in the instance settings, as two lists: those used, most preferred first, and those not used. They are saved as changes to ActivityPub's built-in order (`http_signature_algs: [prefer: …, disabled: …]`, see `ActivityPub.Safety.HTTP.Signatures.signature_algs/1`), so what a later release adds to that order still takes its place.
  """
  use Bonfire.Common.Utils
  alias ActivityPub.Safety.HTTP.Signatures, as: SignaturesAdapter
  alias Bonfire.Common.Settings
  alias Bonfire.Common.Localise.Gettext.Helpers, as: Localise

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
