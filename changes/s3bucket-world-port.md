+++
kind = "added"
library = ["kix.contracts.s3Bucket"]
packages = ["experimental/loki", "experimental/loki-microservices", "experimental/mariadb-cluster"]
+++
`kix.contracts.s3Bucket.helpers.worldPort` returns the port a consumer opens to the world for a bucket outside the cluster, and refuses an in-cluster URL that no Kix instance provides under enforced egress. `loki`, `loki-microservices`, and `mariadb-cluster` now use it, so their manifests are unchanged; `loki-microservices` and `mariadb-cluster` now print `[K0607]` on that refusal, with the same wording as `loki`.
