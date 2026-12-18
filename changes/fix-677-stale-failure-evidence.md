+++
kind = "fixed"
+++
`kix deploy` no longer fails at once on a workload whose pods crashed before the deploy changed something the workload depends on, such as a Job that grants a missing database permission. A crash, an image pull error, or a passed progress deadline now ends the wait only when it happened after the deploy's last change to the workload or to what it depends on. Older failures make Kix wait for the pod to run again. If that wait runs out, the message says the pod failed before the change and shows how to start a new pod.
