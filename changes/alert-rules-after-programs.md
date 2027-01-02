+++
kind = "fixed"
+++
A first deploy that stops halfway no longer leaves an alert that fires for a program that never ran, such as "the proxies are down". Kix now applies the alert rules of an instance, `PrometheusRule` and `VMRule` objects, after the instance's `root` and its Deployments, StatefulSets, and DaemonSets are ready. Rules that are on the cluster stay there, so an alert still fires when a program disappears later. Until the programs are ready, a deploy does not apply changed rules of the same instance either. To stop a noisy alert during an outage, silence it in Alertmanager. The next deploy that finds the programs ready applies the changed rules.
