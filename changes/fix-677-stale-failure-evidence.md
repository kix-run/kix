+++
kind = "fixed"
+++
`kix deploy` now waits for a workload whose pods failed before the deploy changed something the workload depends on, such as a Job that grants a missing database permission. Before, the deploy failed at once on the old failure. A crash, an image pull error, or a passed progress deadline now counts as a failure only when it happened after the change: in a new pod, in a container that ran again since, or as an error the container did not report before. Kubernetes waits up to 5 minutes before it restarts a crashed container, and Kix allows that time once before the timeout starts. If the timeout still runs out, the message says the pod failed before the change. Wait for the container to restart and deploy again, or delete the pod to replace it now.
