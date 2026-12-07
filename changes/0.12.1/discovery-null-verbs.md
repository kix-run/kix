+++
kind = "fixed"
+++
Kix reads the cluster's resource types when an API server sends `null` for a list, as KubeVirt's `subresources.kubevirt.io` does for `verbs`. Before, every command that reads the cluster stopped with "could not discover the resource types supported by the Kubernetes API: … invalid type: null, expected a sequence".
