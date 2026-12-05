+++
kind = "fixed"
cli = ["kix list packages"]
+++
`kix list packages <cluster>` now shows unused `optional = true` instances as `inactive (optional) [<namespace>]` instead of `installed [<namespace>]` or `import [<namespace>]`. An optional instance is unused when no deployed instance requires it or references it in `deps`, and Kix deploys nothing for it. For built-in Kix packages in `availablePackages`, the command now matches instances by package ID instead of instance name. Running a built-in package under any instance name hides its `available` row, and an instance with the same name running another package leaves that row visible. Custom packages have no package ID, so they still match by instance name.
