+++
kind = "changed"
packages = ["experimental/openbao"]
+++
During a change of the unseal key, the reconcile Job of `openbao` waits until a pod has become the leader again. Its log names the pod whose log shows whether the old key can go.
