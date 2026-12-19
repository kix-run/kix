# 2026-12-18 · `kix/packages/experimental/loki/rules.nix` · One rule file that Loki cannot parse stops the ruler loading changes to every tenant's rules.

The build checks a rule file's shape and leaves the LogQL in `expr` to Loki. With Loki 3.7.11, a file with a bad expression makes every rule sync fail with "unable to list rules ... could not parse expression", and the ruler keeps running the rules it had. No alert fires for it: `loki_ruler_config_last_reload_successful` stays 1, because the sync fails before a reload. A build-time LogQL check, or an alert on the ruler's sync errors, would catch it.

Loki 3.7.11 counts no failed sync, so no alert can catch it yet: `syncRules` logs "unable to list rules" and returns (`pkg/ruler/base/ruler.go:579`), `loki_ruler_sync_rules_total` counts every sync whether it fails or not, and the local rule store registers no metric.
