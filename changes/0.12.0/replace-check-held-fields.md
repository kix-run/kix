+++
kind = "fixed"
+++
You no longer need to run `kubectl delete` before replacing a `Service` or `PriorityClass` just because the old object still uses its `spec.ports[].nodePort`, `spec.healthCheckNodePort`, or `globalDefault: true` setting. Previously, `kix plan` and `kix deploy` sent those fields in the dry-run create before deletion, so Kubernetes rejected the new object while the old one remained on the cluster. Kix now omits those fields from the dry-run check before deletion. Kubernetes validates them when Kix creates the new object after deleting the old one. Plan output notes any omitted fields on the replaced object's `↻` line (`replaces[].held_fields` in JSON and YAML).
