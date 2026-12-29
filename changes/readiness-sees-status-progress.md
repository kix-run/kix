+++
kind = "fixed"
+++
`kix deploy` no longer stops with "no readiness progress" while an operator is still updating a custom resource one pod at a time. Kix compared only the field that says whether the resource is ready, which can stay `InProgress` for the whole update. Now any change in the resource's `status` counts as progress, unless only a time in it is new. A resource whose status keeps changing without becoming ready still fails after 5 minutes in total, or after `--timeout` when that is longer.
