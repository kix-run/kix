+++
kind = "added"
library = ["kix.contracts.gateway"]
+++
A gateway package or import can publish `out.backendPods`, the pods its proxies can reach, as a list of `{ namespace; podSelector; ports; }`. `kix.expose` then fails evaluation for an application with a Service that no entry covers.
