+++
kind = "added"
+++
`kix deploy` now warns, after showing the plan, when running pods of one Deployment or StatefulSet already share a node or zone beyond the new `DoNotSchedule` topology spread and one of them keeps its data on its node (a local PersistentVolume, a PersistentVolume with required node affinity, or a `hostPath` volume). The rollout would stop at that pod, because its volume holds it to a node where a sibling still runs, so the warning names the pods and their PersistentVolumeClaims and says to move all but the allowed number off the node before deploying. The check never blocks a deploy. When the account may not list pods, Kix skips it with a note, and when it may not list PersistentVolumeClaims or PersistentVolumes, Kix checks only `hostPath` volumes and says so.
