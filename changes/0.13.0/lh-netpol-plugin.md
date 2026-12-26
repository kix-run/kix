+++
kind = "error"
id = "K4799"
library = ["instances.<namespace>.<instance>.platformIntents", "out.netpol"]
remove-in = "0.14"
removed = true
+++
Move any `platformIntents` set on an instance to `networkPolicy.platformIntents`, giving each entry a cluster-unique name and setting `namespace` on namespaced entries. Setting `platformIntents` on an instance now fails the build with `[K4799]`. If you maintain a custom network policy enforcer (a package or import claiming the `network-policy-enforcer` role), add `mkNamespaceIngressRule { namespaceLabels, ports }` to its `out.netpol` to allow ingress from pods in namespaces matching `namespaceLabels` on the given `Service` ports (reading `targetPort`). Omitting `mkNamespaceIngressRule` fails evaluation with `[K4799]` when `networkPolicy.enable = true`. Custom enforcers no longer need `portsToCilium`, `mkEndpointSelector`, or `mkExternalEgressRule`.
