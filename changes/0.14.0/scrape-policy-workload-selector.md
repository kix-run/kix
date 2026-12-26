+++
kind = "changed"
+++
The scrape policies Kix derives for a Prometheus server can now select a target's pods by the selector of the workload behind it. That happens when exactly one workload backs the target, the target's Service or PodMonitor selects by that workload's selector plus more labels, and no other workload in the build has pods that the workload's selector matches. Kubernetes cannot change a workload's selector, so every pod of the workload matches it, and pods that a roll has not yet replaced stay scrapeable while the roll adds a label to the pods and to the Service's selector. In every other case, including a workload whose selector uses `matchExpressions`, the policies keep the target's own selector, as before.
