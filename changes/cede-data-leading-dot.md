+++
kind = "fixed"
+++
A Secret or ConfigMap whose `ownership.cede` names a data path that starts with a dot, such as `.data` or `.stringData.token`, now skips the build's check that workloads read only keys the object declares. The build skipped that check only for paths without the dot, while `kix check` already accepted both spellings. A ceded field whose name only begins with `data`, such as `dataset`, no longer skips the check.
