+++
kind = "added"
packages = ["experimental/flux"]
+++
New experimental package `flux` runs Flux 2.10.2: source-controller, kustomize-controller, helm-controller, and notification-controller, with the image controllers and source-watcher as options. `flux.out.crds` builds GitRepository, Kustomization, HelmRelease, and the other Flux objects, and a deploy waits until they are ready. The package can take over Flux installed by the Helm chart `flux2` without deleting any Flux object. See [Take over a Flux installation](https://kix.run/docs/how-to/adopt-existing-resources/take-over-a-flux-installation/) for the steps and for the Flux versions that must run first.
