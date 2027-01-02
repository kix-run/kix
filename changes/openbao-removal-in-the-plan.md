+++
kind = "note"
packages = ["experimental/openbao"]
+++
The descriptions of `policies` and `kubernetesAuth.roles` now say how a plan shows the removal of one: as a change of the ConfigMap `<instance>-reconcile`, not as a deletion.
