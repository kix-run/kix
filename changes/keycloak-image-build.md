+++
kind = "note"
packages = ["experimental/keycloak"]
+++
`experimental/keycloak` runs a newer build of the Keycloak 26.8.4 image. Keycloak itself is the same, and the build has newer system libraries. The first deploy after the upgrade replaces the Keycloak pods, so Keycloak is unavailable until a new pod is ready. If you mirror images, add `quay.io/keycloak/keycloak:26.8.4@sha256:d6fa62cdbf02f731d58ecc23d26dc90d3696a7bd839d6452189ad19b454bb165` to your registry.
