+++
kind = "fixed"
cli = ["kix list packages"]
+++
`kix list packages <cluster>` now renders the Helm charts it needs. It failed for a cluster whose options depend on a chart Kix had not rendered on that machine yet.
