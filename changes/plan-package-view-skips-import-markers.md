+++
kind = "fixed"
+++
`kix diff` (against a snapshot) and `kix plan --read-only` no longer list leftover import-marker objects from an earlier version of Kix as removed packages with 0 resources. These unused markers are still reported as orphans (`prune` in JSON, or listed individually with `-v`).
