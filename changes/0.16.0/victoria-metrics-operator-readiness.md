+++
kind = "fixed"
packages = ["victoria-metrics-operator"]
+++

The operator's pod counts as ready once the operator answers `/ready`, instead of as soon as its process runs. The pod restarts once with this update.
