+++
kind = "fixed"
+++
A deploy after a failed deploy that had already applied every object now records its build as the current deployment. Before, `kix deploy` printed "Nothing to apply" and marked the failed record Superseded, which left the cluster with no current deployment record. The next deploy then planned every object as added, and it could change a Deployment's selector in place instead of replacing the Deployment. `kix rollback` follows the same rule.
