`group_actor.json` is a capture. The documents a Mobilizon group sends and serves about its members (members collection and pages, Member, Join, Accept, Leave, Remove, Update) are built by `test/support/mobilizon_shapes.ex`, each citing the Mobilizon source (commit f2590486f) its shape comes from.

The Event captures (`event-banner-nolocation.json`, `group-event-place.json`, `group-event-address-in-name.json`) are from the Yonder repository: see `../gancio/README.md`.

`event-website-link.json` is our own capture of an `Event` fetched from mobilizon.fr (Mobilizon 5.3.0) on 22 December 2026, with the host rewritten to `mobilizon.local` and the `@context` cut to its two URLs. Its online address is an `attachment` `Link` named "Website", with `onlineAddress` left out.
