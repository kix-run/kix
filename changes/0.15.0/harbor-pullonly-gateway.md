+++
kind = "added"
packages = ["harbor"]
+++
`harbor` takes an optional `pullonlyGateway` dependency. When it is wired, the pull-only route attaches to that Gateway, and the full Harbor stays on `gateway` or `ingressNginx`. Every host on a Gateway answers on all of its addresses, so put the pull-only route on a public Gateway of its own and keep the full Harbor on one that is not public. The build warns (`package.harbor.pullonlySharesGateway`) when the pull-only host shares the full Harbor's Gateway. The package also publishes the route's name as `out.pullonlyRoute`, for a policy that targets it.
