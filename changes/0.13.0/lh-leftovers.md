+++
kind = "error"
library = ["kix.operandPolicy", "kix.attachCtxDeep", "kix.buildConfigInjections", "kix.buildResolutionIndex", "kix.discoverBuildDeps", "kix.evaluateImportInstance", "kix.evaluateInstance", "kix.helmTemplateDerivation", "kix.isClusterScopedKind", "kix.mkActivation", "kix.mkImportResource", "kix.mkManifest", "kix.mkPackageInstance", "kix.resolveDeclaredDeps", "kix.resolveDepTargets", "kix.resourceId"]
id = "K9152"
remove-in = "0.14"
removed = true
+++
In custom packages, replace `spec` in any `kix.operandPolicy` call with `selector` (the target pods' `matchLabels` set) and `ingress` or `egress` rules built with `scope.networkPolicyEnforcer.netpol`. Passing the removed `spec` argument (a full `CiliumNetworkPolicy` `spec`) now fails evaluation with `[K9152]`. Also remove any references in packages or cluster definitions to fifteen internal functions that the Kix library no longer exports: `kix.attachCtxDeep`, `kix.buildConfigInjections`, `kix.buildResolutionIndex`, `kix.discoverBuildDeps`, `kix.evaluateImportInstance`, `kix.evaluateInstance`, `kix.helmTemplateDerivation`, `kix.isClusterScopedKind`, `kix.mkActivation`, `kix.mkImportResource`, `kix.mkManifest`, `kix.mkPackageInstance`, `kix.resolveDeclaredDeps`, `kix.resolveDepTargets`, and `kix.resourceId`. Reading any of these functions fails evaluation with `[K9152]`. They were internal helpers with no public replacement.
