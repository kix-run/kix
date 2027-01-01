+++
kind = "changed"
packages = ["experimental/openbao"]
+++
`openbao` writes an audit log: every request and its response is one line of JSON in the container's log, with secret values hashed. OpenBao answers no request that it cannot log. With a `prometheus` dependency, the new alert `OpenBaoAuditStuck` fires when requests wait and no line is written. The deploy restarts the pods, and this first time a standby can refuse requests for some seconds. To leave the audit log out, set `auditLog.enabled = false`.
