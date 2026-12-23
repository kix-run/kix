+++
kind = "fixed"
cli = ["kix deploy"]
+++
`kix deploy` now applies a changed autoscaler although the unchanged workload it scales is not ready. Before, a deploy that lowered the maximum of an autoscaler failed when the cluster had no room for the pods the autoscaler had asked for, because Kix waited for those pods first.
