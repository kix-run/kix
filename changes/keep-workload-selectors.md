+++
kind = "added"
+++
An instance can keep the live selector of each of its workloads. `instances.<namespace>.<name>.selectors."<Kind>/<name>"` sets the exact `spec.selector.matchLabels` of one Deployment, DaemonSet, or StatefulSet. Use it to adopt an installation whose workloads each have a selector of their own, which one `selectorLabels` value cannot match. The build refuses an entry that matches no workload of the instance.
