+++
kind = "error"
library = ["kix.expose"]
id = "K4565"
remove-in = "0.16"
removed = true
+++
`kix.expose` no longer takes `partName` or `exposurePart`, and a call that passes either one, even as `null`, fails with `[K4565]`. Remove the argument. Without `route`, the parts are named `route` and `exposure`, so change references such as `self.web` to `self.route`. If the call published a second route, replace `partName` with a route id such as `route = "admin";`, and add `options.admin.ingress = kix.options.ingress;` to the package. That route's parts are `adminRoute` and `adminExposure`.
