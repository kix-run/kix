# 2026-12-01 · package `options` · `lib.types.functionTo` hides a function option's argument names, so authors type function options as `raw`.

A field report (Kix 0.10.0) said the argument names of a function option disappear under `lib.types.functionTo`, so the author gave up the type check and used `raw`. Kix has no option type that checks a function and records what it takes.
