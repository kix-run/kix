# 2026-12-15 · `kix/packages/experimental/spegel` · The spegel-bootstrap Service gets a scorecard warning about its selector.

`kix check spegel` reports that `spegel-bootstrap` has selector labels that Kix cannot trace to a workload. The package sets its selector from `self.daemonset.rawSelector`, so Kix does not link the Service to the DaemonSet the way `kix.service.fromWorkload` does. The warning also appears at 0.8.2, so the 0.8.3 bump did not cause it. Look at the `bootstrap` resource in `default.nix` and at the selector-tracing rule in the scorecard.
