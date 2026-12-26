+++
kind = "fixed"
packages = ["valkey"]
+++
A `valkey` with Sentinel no longer loses confirmed writes in two cases. In the first, all pods stopped and started again, and a pod that was away during the last failover became the primary with its old data. Now `valkey-server` starts once more than half of the pods have told which one was the primary, and Sentinel promotes a pod only after it has copied the primary's data. When the last primary never returns, you choose the pod to promote, as the Valkey guide describes. In the second, a primary crashed and came back while Sentinel promoted another pod, and both took writes for a while. Now the crashed one waits until Sentinel is done, and starts as a replica. A crash of only the primary's process therefore also moves the primary to another pod, which takes a few seconds. The first deploy replaces the StatefulSet object, because its pods now start together. The pods and their data stay, and restart one at a time.
