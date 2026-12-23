+++
kind = "note"
+++
If you run `kix deploy` with a Kubernetes role that you wrote yourself, allow it to `list` `endpointslices` in the API group `discovery.k8s.io` before you upgrade. To tell whether an imported Service is ready, Kix now reads its EndpointSlices, where it used to read its `Endpoints` object. Without the permission, a deploy that waits for an imported Service times out, and the message names the missing permission.