+++
kind = "fixed"
packages = ["experimental/mariadb-cluster"]
+++

`mariadb-cluster` gives a server ten minutes to start, instead of less than one, and five minutes to stop, instead of 30 seconds, so a server that recovers after a crash is not killed again and again. A replica whose replication has stopped is no longer restarted over and over, so you can repair it. It still counts as not ready, so the Services send it no reads. The servers restart once with this update, and a replicated instance changes its primary once.
