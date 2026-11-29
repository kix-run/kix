+++
kind = "changed"
cli = ["kix deploy --plan"]
+++
You no longer need to repeat `--only` when running `kix deploy --plan <file>` on a partial plan saved with `kix plan --only ... --out`: Kix deploys the instances recorded in the plan. If you also pass `--only`, it must list the same instances as the plan, or Kix stops before changing the cluster.
