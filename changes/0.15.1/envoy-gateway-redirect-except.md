+++
kind = "added"
packages = ["experimental/envoy-gateway"]
+++
`envoy-gateway` adds an `httpsRedirectExcept` option: the names of HTTP listeners that `httpsRedirect` leaves out, for clients that support only plain HTTP. These listeners keep their own `allowedRoutes`, and one can share port 80 with a redirected listener when its `hostname` differs.
