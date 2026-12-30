+++
kind = "note"
library = ["kix.healthCheck", "kix.webhookCheck"]
+++
Health checks now use the images `docker.io/library/python:3.13.18-slim` and `docker.io/curlimages/curl:8.24.0`, and webhook checks use `registry.k8s.io/kubectl:v1.38.0`. The first deploy after the upgrade runs each of these checks once more, and restarts the pods of packages that use the same Python image, such as `experimental/loki` when it stores logs in a bucket. If you mirror images, add these to your registry.
