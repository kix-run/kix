+++
kind = "added"
packages = ["experimental/envoy-gateway"]
+++
`envoy-gateway` adds an `httpsRedirectStatusCode` option for the answer of `httpsRedirect`, which stays 301 by default. Set it to 308 so that a client repeats a `POST` to an `http://` URL with the same method and body.
