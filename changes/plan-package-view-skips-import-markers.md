+++
kind = "fixed"
+++
`kix diff` (when comparing against a snapshot) and `kix plan --read-only` no longer show unused import markers from an earlier version of Kix as removed packages with 0 resources. Kix still reports them as orphans: summarized in text output, listed individually with `-v`, and included under `prune` in JSON and YAML.
