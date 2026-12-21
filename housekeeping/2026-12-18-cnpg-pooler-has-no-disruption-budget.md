# 2026-12-18 · `kix/packages/experimental/cnpg-pooler` · A multi-instance Pooler gets no PodDisruptionBudget, so a drain can take every PgBouncer pod at once.

The operator renders no budget for a Pooler, and neither does the package.
Every other operator package with spread renders or asks for one. Render a
budget that selects the pooler pods, with `maxUnavailable = 1`.
