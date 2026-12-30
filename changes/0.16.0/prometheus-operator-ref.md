+++
kind = "added"
packages = ["experimental/prometheus-operator-ref"]
+++
`prometheus-operator-ref` lets packages scrape and alert through a Prometheus operator that something else installs, such as a Helm chart or the platform. It installs nothing, and it gives the `prometheus` dependency the same builders as the operator packages. With `kinds = "victoria-metrics"` they write VMServiceScrape, VMPodScrape, and VMRule objects.
