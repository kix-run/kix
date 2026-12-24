+++
kind = "error"
id = "K3184"
permanent = true
+++
Lower the maximum of any autoscaler that can scale a Deployment or StatefulSet at availability `"zone"` to more replicas than the declared zones can hold, or set `instances.<namespace>.<name>.availability = "node"` for that workload. With three zones and one replica per zone, the maximum is 3. The build now fails with `[K3184]` for a `HorizontalPodAutoscaler`, a KEDA `ScaledObject`, or an `HTTPScaledObject` above the limit, and counts KEDA's default of 100 when the object sets no maximum. Before, the extra pods stayed Pending under load, and every later `kix deploy` failed while it waited for them.
