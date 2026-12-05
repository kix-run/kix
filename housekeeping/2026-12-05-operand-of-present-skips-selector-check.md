# 2026-12-05 · `kix/lib/eval/validate.nix` · A selector is not checked once `kix.run/operand-of` names a resource in the build.

Checks 4, 12, and 14 accept any selector when the annotation resolves, so a typo in the selector of a policy, Service, or PodDisruptionBudget over operator pods still passes. Operator packages publish the labels of the pods they create (`out.operandSelectors`, `factBehavior.podSelector`), and the netpol plugin reads them, but validation does not compare a selector with them.
