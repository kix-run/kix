+++
kind = "fixed"
packages = ["experimental/mariadb-cluster"]
+++

`mariadb-cluster` gives a server ten minutes to start, instead of less than one, and five minutes to stop, instead of 30 seconds, so Kubernetes does not kill a server that takes long to recover after a crash. The servers restart once with this update, and a replicated instance changes its primary once.
