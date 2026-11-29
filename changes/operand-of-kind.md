+++
kind = "error"
id = "K9077"
+++
If a build fails with `[K9077]`, change the `kix.run/operand-of` annotation it names on a `Service`, `NetworkPolicy`, or `PodDisruptionBudget`. Set it to the custom resource or the workload (such as a `Deployment`, `StatefulSet`, or `Job`) whose controller creates the selected pods. Earlier releases accepted any resource in the namespace, such as a `ConfigMap` or the policy itself. A selector with a typo then passed the check without matching any pods.
