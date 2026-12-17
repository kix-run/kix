# 2026-12-15 · `kix/lib/meta.nix` · An instance cannot claim a key built from its own config, so two instances that take the same external name are not refused.

`meta.conflictsWith` is fixed for the whole package, so garage-bucket cannot
claim `garage-bucket:<garage>/<bucket>`. Two instances that write one bucket
both build, and the last Job to run sets the lifecycle rules (a Limit in its
header). The same gap applies to any facade that names something inside a
shared server: a database, a queue, a key ID. Options:

- (a) Let `meta.conflictsWith`, or a build output, depend on the instance's
  config. Cost: meta is read before config today (auto-instantiation and
  `kix.peekPackageMeta` peek it without one), so the check moves after
  config is evaluated, and meta's contract changes for every reader of it.
- (b) A scope call inside `build`, such as `scope.claim { key; what; }`,
  that the cluster checks across instances, failing with one readable
  error naming both instances and what they claim. Cost: a new cluster-wide
  collection pass and error, and a doc entry; no change to meta.
- (c) Keep a documented Limit per package. Cost: nothing to build, but the
  user finds out at runtime, if at all.

Recommended: (b). It keeps meta static and gives the error the user needs.
