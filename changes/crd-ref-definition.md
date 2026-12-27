+++
kind = "added"
library = ["scope.mkCRDRef", "kix.mkImport"]
+++
`scope.mkCRDRef` and the `crds` entries of `kix.mkImport` take a new optional `definition`, the `CustomResourceDefinition` manifest of a CRD that is installed outside the build. Kix then checks custom resources of that kind against its schemas (`validation.customResourceMatchesSchema`), as it does for the CRDs it deploys, so a misspelt field fails the build. Kix does not deploy the manifest.
