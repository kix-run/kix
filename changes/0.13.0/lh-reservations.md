+++
kind = "fixed"
library = ["kix.mergeGuarded", "kix.mergeEnv", "kix.expose"]
+++
When an instance or caller sets a field or environment variable reserved by a package, errors from `kix.mergeGuarded` and `kix.mergeEnv` now note that `partsOverlays` can modify the built resource after the package's checks, matching `kix.mergeArgs`. `kix.expose` now reports the failing instance (and package, for built-in packages) when a `paths` entry uses an unsupported Gateway API `pathType` or when an exposed `Service` omits `out.port` and no `port` is set. In Gateway mode, a `paths` entry without `port` for a `Service` that omits `out.port` now also names the `Service` part in the error, matching Ingress mode.
