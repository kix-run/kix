+++
kind = "added"
+++
`kix deploy` now warns before confirmation when a Deployment or StatefulSet has more replicas than its `DoNotSchedule` topology spread lets the cluster's nodes hold. It counts the nodes the pods can use (after `nodeSelector`, required node affinity, and taints the pods do not tolerate), and names how many replicas will stay Pending. When the spread does not yet cap each node or zone, the warning says that the replicas share a node or zone today and how many would stay Pending once Kix allows only the spread's `maxSkew` on each.
