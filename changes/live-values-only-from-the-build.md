+++
kind = "changed"
cli = ["kix plan -o json", "kix diff -o json"]
+++
Kix shows a live value only if the build sets it. This covers the environment variables, `command`, and `args` of containers, and the values of ConfigMaps, in the output of `kix plan`, `kix deploy`, and `kix diff`, in plan files, and in `kix-snapshot.json`. Any other live value reads `(live value differs from the build, not shown)`. A script that reads live values from the JSON output gets this text for them. The plan still says which variable, argument, or key differs, and it lists the ones that the deploy leaves on the object (`live_values_kept` in the JSON output). The `kubectl.kubernetes.io/last-applied-configuration` annotation is hidden on every kind.
