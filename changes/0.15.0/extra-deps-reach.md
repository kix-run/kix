+++
kind = "fixed"
library = ["scope.mkResource"]
+++
An instance that depends on another one now also waits for the resources that the other package links to its main resource only through `extraDeps`, as it already did for `requires`. This includes the network policy that lets a gateway or an ingress controller reach an application exposed with `kix.expose`. `kix check` no longer warns that such a resource is not referenced (`library.unreferencedResource`).
