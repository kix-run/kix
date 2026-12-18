+++
kind = "error"
library = ["kix.expose"]
id = "K4565"
remove-in = "0.15"
+++
Remove `partName` and `exposurePart` from `kix.expose` calls. Kix now stops the build with `[K4565]` when a call passes either one, even as `null`. A call without `route` builds the parts `route` and `exposure`, the same names these arguments defaulted to. If a call used them to publish a second route, set `route` instead, such as `route = "admin";`, and declare `options.admin.ingress = kix.options.ingress;` in the package. The route's parts are then `adminRoute` and `adminExposure`, and `self.adminExposure.url` holds its URL.
