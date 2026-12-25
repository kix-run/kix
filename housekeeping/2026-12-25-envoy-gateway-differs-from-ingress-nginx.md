# 2026-12-25 · `kix/packages/experimental/envoy-gateway` · A project that moves from ingress-nginx meets differences that neither the package nor the docs cover.

All of this was measured on kind with Envoy Gateway 1.10.1. None of it is on
a page of the docs.

**Settings that exist, and that a docs page should name**

- A header with an underscore gets 400. `clientTrafficPolicy` with
  `headers.withUnderscoresAction: DropHeader` does what nginx does.
- HTTP/1.0 gets 426. `http1.http10` allows it, if the client sends a Host
  header.
- An app can receive a forged `X-Forwarded-Host`. `earlyRequestHeaders.set`
  with `%REQ(:AUTHORITY)%` replaces it.
- With `clientIPDetection.xForwardedFor.trustedCIDRs` set, Envoy passes on a
  forged `X-Forwarded-Proto: https` from a sender outside those ranges. With
  the defaults it does not. This needs a warning. The cure is a policy on the
  Gateway that sets the header to `http`, and a second one with `sectionName`
  for the HTTPS listeners that sets `https`. The second replaces the first, so
  it must repeat every other setting.
- Envoy redirects a path with `%2F` and merges `//`.
  `path.escapedSlashesAction: KeepUnchanged` and `disableMergeSlashes: true`
  pass both on.

**What the package cannot do yet**

- Set a BackendTrafficPolicy for the whole Gateway. A route without a timeout
  ends after 15 seconds, also in the middle of an answer. `requestTimeout: 0s`
  with `streamIdleTimeout: 60s` ends it after 60 seconds of silence, as nginx
  does. A route's own `request: 0s` does not lift that limit.
- Leave an HTTP listener out of `httpsRedirect`, for devices that speak only
  plain HTTP. Two HTTP listeners then share port 80, and Envoy Gateway refuses
  a ClientTrafficPolicy with `sectionName` for them (`Accepted=False`). They
  fall back to the defaults without an error from Kix. Only a policy on the
  whole Gateway reaches them.
- Take a separate `clientTrafficPolicy` for the HTTPS listeners.
- Limit the proxies' egress to named namespaces. Today it is every pod.

**What `kix.expose` cannot do yet**

- Write an Ingress and an HTTPRoute for one instance during a move. The design
  has to say which of the two gives the app its URL, and which one publishes
  the DNS name.
