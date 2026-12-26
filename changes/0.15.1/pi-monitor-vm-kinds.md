+++
kind = "fixed"
+++
A package's PackageInstance now requires its other monitor and scrape objects, such as VMServiceScrape, VMPodScrape, and VMProbe, as it already required its ServiceMonitor, PodMonitor, PrometheusRule and VMRule objects. Before, nothing in the instance reached them, so the deploy did not order them with the rest of the package, and the `pi-wiring-cluster-<name>` check failed for a cluster that has them. The first deploy after the upgrade changes the `kix.run/depends-on` annotation of each PackageInstance with such objects.
