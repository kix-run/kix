+++
kind = "added"
packages = ["harbor"]
+++
`harbor` adds `pullonly.ingress`, a second host on a Gateway API route that serves image pulls only: GET and HEAD under `/v2/` and GET on `/service/token`. Pushes, the web page, the API, and metrics get 404 there. It needs `deps.gateway`; with `deps.ingressNginx` the build refuses it, because an Ingress cannot match a method. The package header shows an Envoy Gateway policy that refuses request bodies on that host, which a public pull-only address should add.
