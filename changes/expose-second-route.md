+++
kind = "added"
library = ["kix.expose"]
+++
`kix.expose` now publishes a second route from the same instance when the call sets `route`, for example an admin console on its own hostname. Add `options.admin.ingress = kix.options.ingress;` to the package and call `kix.expose` again with `route = "admin";`. That route is named `<instance>-admin`, reads its host and other settings from `config.admin.ingress`, and its URL is `self.adminExposure.url`. Calls without `route` build the same resources as before.
