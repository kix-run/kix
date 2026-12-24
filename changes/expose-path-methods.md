+++
kind = "added"
library = ["kix.expose"]
+++
A `kix.expose` `paths` entry takes `methods`, such as `[ "GET" "HEAD" ]`, to limit it to those HTTP methods on a Gateway API route. Left out, the entry matches every method, as before. `GET` does not include `HEAD`. An empty list, a method Gateway API does not accept, and `methods` through an Ingress fail the build, because an Ingress cannot match a method.
