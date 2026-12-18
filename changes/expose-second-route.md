+++
kind = "added"
library = ["kix.expose"]
+++
`kix.expose` takes `route`, so one instance can publish a second route. With `route = "admin";`, the route is named `<instance>-admin`, reads its settings from `config.admin.ingress`, and puts `admin` in the names of its TLS Secret, network policies, and derived host, and of its parts `adminRoute` and `adminExposure`. The package declares `options.admin.ingress = kix.options.ingress;`. Calls without `route` build the same resources as before.
