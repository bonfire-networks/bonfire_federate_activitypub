defmodule Bonfire.Federate.ActivityPub.RuntimeConfig do
  @behaviour Bonfire.Common.ConfigModule
  def config_module, do: true

  # Keyed by `{declared type, local type}`: that pair IS the key, so defaults and env overrides merge per pair for free.
  # Strings, not atoms: `AdapterUtils.rewrite_actor_type/2` compares against the AS2 type string, and env-provided names must never be turned into atoms anyway.
  # `fedigroups.local` is the stand-in host our captured fixtures carry, so the interop tests exercise this default rather than a hand-configured allowlist
  @default_rewrite_actor_types [{{"Service", "Group"}, ["fedigroups.social", "fedigroups.local"]}]

  @env Application.compile_env(:bonfire, :env)

  def config do
    import Config

    config :bonfire,
      # enable/disable logging of federation logic
      log_federation: true,
      federation_fallback_module: Bonfire.Social.APActivities,
      # Well-known singleton actors that must ALWAYS keep their stable username-based AP URL,
      # never the ULID scheme (see Bonfire.Common.URIs `new_actor_scheme?/1`). The service /
      # instance actor has a hand-crafted id that sorts after real ULIDs, so without this it
      # would be wrongly treated as a "new" actor once a `:ulid_actor_ids_since` cutoff is set.
      reserved_username_actor_ids: [
        Bonfire.Federate.ActivityPub.AdapterUtils.service_character_id()
      ]

    # How to handle an incoming actor whose declared type misrepresents what it is; documented on `AdapterUtils.rewrite_actor_type/2`, which reads it
    config :bonfire_federate_activitypub,
      rewrite_actor_types:
        Bonfire.Common.EnvConfig.pairs(@default_rewrite_actor_types,
          prefix: "AP_REWRITE_ACTOR_TYPES",
          transform_keys: &String.capitalize/1
        )

    # Env vars that existed before `incoming_signatures` (see `ActivityPub.Safety`), each setting its key only when it is set, over the defaults in ember's `activity_pub.exs`:

    # a delivery with no signature of any kind, which its origin does not serve either, is accepted with ACCEPT_UNSIGNED_ACTIVITIES=1
    # ⚠️ this takes anyone's word for who sent an activity: anyone can then send activities as any actor, and only the origin checks (an object's id on its actor's host) still hold. We recommend not enabling it outside of testing.
    if System.get_env("ACCEPT_UNSIGNED_ACTIVITIES") == "1" do
      config :activity_pub, :incoming_signatures, unsigned: :accept
    end

    # Linked Data signatures (`RsaSignature2017`) in incoming documents are checked with VERIFY_LD_SIGNATURES=1, else handled as absent (see `ActivityPub.Safety.LinkedDataSignatures.enabled?/0`)
    if System.get_env("VERIFY_LD_SIGNATURES") == "1" do
      config :activity_pub, :incoming_signatures, ld_signatures: :verify
    end

    # Record every document a remote sends us verbatim, pushed or fetched, for interop research — see `Testing.Interop.capture/2`.
    # Writes unbounded amounts of other instances' traffic to disk, so it stays a dev/test tool: gated on the same `:env` check that decides whether `Testing.Interop` is compiled at all, so the two can't disagree, and off even there unless explicitly asked for.
    if @env in [:test, :dev] and
         not Bonfire.Common.EnvConfig.blank?(System.get_env("AP_CAPTURE_JSON")) do
      config :activity_pub,
        document_observer: {Bonfire.Federate.ActivityPub.Testing.Interop, :capture}
    end

    # Auto-record (once, at each instance's first boot with this code) the per-instance cutoff that switches NEW actors to the ULID-based AP URL scheme — see `new_actor_scheme?/1` in `Bonfire.Common.URIs` and `Bonfire.Common.Settings.IdCutoffs`. Existing actors keep their username URLs forever. Keyword list so declarations from other extensions deep-merge.
    config :bonfire_common, Bonfire.Common.Settings.IdCutoffs,
      record: [ulid_actor_ids_since: true]
  end
end
