+++
kind = "fixed"
library = ["deps.<name>.config"]
+++
A package's `deps.<name>.config` function now reads the consumer instance's `config` using the consumer's resolved availability level and the cluster's `defaultLimits`. Previously, it evaluated option defaults as if availability were `"none"`, so fields such as `replicas` could differ from the values the consumer deployed with.
