+++
kind = "added"
cli = ["kix plan -o json", "kix deploy --log-format json"]
+++
The JSON plan gives each `prune` entry a `data` object (`answer`, `why`, and `outcome`) and counts the deletes that delete data in `packages.summary.deleted_with_data`. The deploy log's `prune_start` event lists the objects whose delete deletes data under `deletes_data`.
