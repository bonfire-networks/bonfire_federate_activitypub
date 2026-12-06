defmodule Bonfire.Federate.ActivityPub.Web.SignatureAlgsLive do
  @moduledoc "The algorithms this instance signs HTTP requests with, in order, each turned on or off, on the federation extension's instance settings page. Reads and saves through `Bonfire.Federate.ActivityPub.SignatureAlgs`."
  use Bonfire.UI.Common.Web, :stateless_component

  # its title and description are shown by the settings page, so the lists have none of their own
  declare_settings_component(l("Signature algorithms"),
    icon: "ph:key-duotone",
    description:
      l(
        "Each request from this instance is signed with the highest algorithm in the used list that the receiving server can check. Post-quantum signatures (like ML-DSA) are designed to resist future quantum computers that may be able to forge other ones. Higher levels are stronger, but make each request bigger and slower, and fewer servers accept them. An algorithm turned off is also refused when another server signs with it. Existing keys are kept even when turned off, so what was already signed with them can still be checked. RSA is the fallback: most servers support it, so any algorithms listed below RSA are not used for outgoing signatures, and RSA is used to sign requests to servers that accept nothing else even when disabled."
      ),
    scope: :instance
  )

  prop scope, :any, default: :instance
end
