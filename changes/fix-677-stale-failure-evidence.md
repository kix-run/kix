+++
kind = "fixed"
+++
`kix deploy` no longer fails at once on a workload whose pods crashed before the deploy changed something the workload depends on, such as a Job that grants a missing database permission. When a deploy changes something a workload depends on, a crash, an image pull error, or a passed progress deadline ends the wait only when it comes after that change: from a pod that did not exist before it, from a container that ran again since, or as an error the container did not report before. Kix waits once for a crashed container to come out of its crash-loop back-off, up to 5 minutes, before the timeout starts. If the wait still runs out, the message says the pod failed before the change: wait for the container to restart and deploy again, or delete the pod to start it now.
