# 2026-12-22 · `kix/lib/meta.nix` · Kix ignores a `meta` key it does not know, so a misspelt or removed key has no effect and gives no error.

A package that sets `meta.podSecurity = "privileged"` would build with its namespace at `baseline` if the `[K5880]` refusal in `checkMetaStatic` went away, and the API server would then reject the pods its operator creates. Every other removed form fails as an unknown option, argument, or attribute once its refusal is gone. A removed `meta` key does not, so its refusal can never be dropped on schedule. That moved K5880 from 0.14 to 0.18 so far, and `meta.conflictsWith` (`[K8891]`) from 0.17 to 0.18.

Kix cannot refuse every key it does not know, because unknown keys have a use. A cluster's own scorecard rule receives the package's `meta` (`appliesTo` and `check`), and the scorecards tutorial in kix-examples marks its packages with `meta.provides` and matches on it. Ways to fix it:

1. Give such facts one place, such as `meta.facts`, whose content Kix never reads, and refuse every other unknown key with an error that lists the fields there are. Costs one new field and one `error` record, and the tutorial changes. Both refusals above can then go for good. Recommended.
2. Warn about an unknown key. Costs least, but packages that mark themselves for a rule get a warning for correct code, and a removed key still builds something else.
3. Set `permanent = true` on both records. Nothing breaks, but every key removed later needs its own refusal forever, and a misspelt key still has no effect.
