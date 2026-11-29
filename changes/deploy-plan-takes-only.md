+++
kind = "changed"
cli = ["kix deploy --plan"]
+++
`kix deploy --plan <file>` now deploys the instances that a partial plan (saved with `kix plan --only ... --out`) names, without requiring you to repeat `--only`. If you pass `--only`, it must name the same instances as the plan, otherwise Kix stops before changing the cluster.
