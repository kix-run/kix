+++
kind = "fixed"
+++

`kix deploy` no longer times out on an imported or operator-created Service that has no selector and whose EndpointSlices an operator writes itself. Kix now reads the Service's EndpointSlices instead of its `Endpoints` object, which Kubernetes does not create for such a Service. A deploy with a restricted role needs permission to list `endpointslices` in the API group `discovery.k8s.io`.
