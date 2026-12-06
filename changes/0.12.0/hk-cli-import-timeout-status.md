+++
kind = "fixed"
+++
When a deploy times out waiting for an imported resource, the error now includes the last status Kix saw, such as `Service exists, waiting for ready endpoints`. Previously, every import timeout reported that the resource was not found, even when it existed on the cluster and was not ready.
