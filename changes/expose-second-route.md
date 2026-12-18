+++
kind = "added"
library = ["kix.expose"]
+++
`kix.expose` takes `nameSuffix` and `optionPath`, so one instance can publish a second route. With `nameSuffix` set, the route is named `<instance>-<nameSuffix>`, and its TLS Secret and derived host follow that name. Without it, the route keeps the instance name. `optionPath` names the `kix.options.ingress` set the route reads, such as `"admin.ingress"`, and defaults to `"ingress"`. A second call also sets `partName` and `exposurePart`. Existing calls build the same resources as before.
