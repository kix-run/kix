+++
kind = "changed"
cli = ["kix deploy --plan"]
+++
You no longer need to repeat `--only` when running `kix deploy --plan <file>` on a plan saved with `kix plan --only`. Kix deploys the instances saved in the plan. If you still pass `--only`, it must name the same instances as the plan, or Kix stops before changing the cluster.
