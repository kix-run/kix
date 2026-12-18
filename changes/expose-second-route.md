+++
kind = "added"
library = ["kix.expose"]
+++
`kix.expose` takes a new argument, `route`, so one instance can publish a second route. With `route = "admin";`, the route is named `<instance>-admin` and reads its settings from `config.admin.ingress`, which the package declares with `options.admin.ingress = kix.options.ingress;`. The route's TLS Secret, network policies, and derived host also include `admin`, and its parts are `adminRoute` and `adminExposure`. Calls without `route` build the same resources as before.
