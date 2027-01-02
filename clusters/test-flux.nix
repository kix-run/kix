# clusters/test-flux.nix: all seven Flux controllers, deploying one
# application from a Git repository and one from a Helm chart, under Cilium
# default deny.
#
# `apps` holds the Flux objects, built with `flux.out.crds`: a GitRepository
# and a Kustomization that installs podinfo into `web`, an OCIRepository and a
# HelmRelease that installs podinfo's chart into `chart`, an ArtifactGenerator
# whose artifact another Kustomization installs into `composed`, and an
# ImageRepository with an ImagePolicy. The deploy waits until each is Ready, so
# it finishes only when source-controller reaches github.com and ghcr.io, the
# other controllers fetch from it, and the applications run.
# prometheus-operator and a Prometheus server scrape the controllers. The
# cluster needs internet access.
#
# A live test should see, after the deploy:
#   1. `kubectl get gitrepository,kustomization,helmrelease,ocirepository,imagepolicy -A`
#      with READY True everywhere.
#   2. Deployment podinfo in `web`, `chart`, and `composed`.
#   3. An `up` series of 1 for each of the seven `*-controller-metrics` and
#      `source-watcher-metrics` Services.
#   4. No `forbidden` in the controllers' logs.
#
# Build:  kix check flux
# Kind:   scripts/kind-for-test.sh flux

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  appsPackage =
    { scope, ... }:
    {
      meta = {
        description = "Flux objects that install podinfo from Git and from a chart";
        owner = "app-team";
      };
      build =
        { self, flux, ... }:
        let
          inherit (flux.out) crds;
        in
        {
          repository = scope.mkCR crds.GitRepository {
            name = "podinfo";
            spec = {
              interval = "10m";
              url = "https://github.com/stefanprodan/podinfo";
              ref.tag = "6.11.0";
            };
          };

          kustomization = scope.mkCR crds.Kustomization {
            name = "podinfo";
            spec = {
              interval = "10m";
              path = "./kustomize";
              prune = true;
              wait = true;
              targetNamespace = "web";
              sourceRef = {
                kind = "GitRepository";
                name = self.repository.out.name;
              };
            };
          };

          chart = scope.mkCR crds.OCIRepository {
            name = "podinfo-chart";
            spec = {
              interval = "10m";
              url = "oci://ghcr.io/stefanprodan/charts/podinfo";
              ref.tag = "6.11.0";
              layerSelector = {
                mediaType = "application/vnd.cncf.helm.chart.content.v1.tar+gzip";
                operation = "copy";
              };
            };
          };

          release = scope.mkCR crds.HelmRelease {
            name = "podinfo";
            spec = {
              interval = "10m";
              targetNamespace = "chart";
              releaseName = "podinfo";
              chartRef = {
                kind = "OCIRepository";
                name = self.chart.out.name;
              };
            };
          };

          # source-watcher takes one folder out of the repository, and
          # kustomize-controller installs it into `composed`.
          generator = scope.mkCR crds.ArtifactGenerator {
            name = "podinfo";
            spec = {
              sources = [
                {
                  alias = "repo";
                  kind = "GitRepository";
                  name = self.repository.out.name;
                }
              ];
              artifacts = [
                {
                  name = "podinfo-kustomize";
                  copy = [
                    {
                      from = "@repo/kustomize/**";
                      to = "@artifact/";
                    }
                  ];
                }
              ];
            };
          };

          composed = scope.mkCR crds.Kustomization {
            name = "podinfo-composed";
            requires = [ self.generator ];
            spec = {
              interval = "10m";
              path = "./";
              prune = true;
              wait = true;
              targetNamespace = "composed";
              sourceRef = {
                kind = "ExternalArtifact";
                name = "podinfo-kustomize";
              };
            };
          };

          images = scope.mkCR crds.ImageRepository {
            name = "podinfo";
            spec = {
              interval = "1h";
              image = "ghcr.io/stefanprodan/podinfo";
            };
          };

          policy = scope.mkCR crds.ImagePolicy {
            name = "podinfo";
            spec = {
              imageRepositoryRef.name = self.images.out.name;
              policy.semver.range = "6.11.x";
            };
          };

          root = {
            resource = self.kustomization;
            requires = [
              self.composed
              self.release
              self.policy
            ];
          };
        };
    };
in
kix.buildCluster {
  name = "flux";
  modules = [
    (approvals.cilium { })
    (approvals.flux {
      namespace = "flux-system";
      name = "flux";
    })
    kix.flavors.kind
    {
      cluster.availability.default = "none";
      # kind runs with the default CNI disabled, so the managed cilium
      # instance fills the cni role.
      cluster.roles.cni = {
        binding = "absent";
        provider = null;
      };
      networkPolicy.enable = true;
      instances.kube-system.cilium.package = packages.experimental.cilium;

      instances.monitoring = {
        prometheus-operator.package = packages.experimental.prometheus-operator;
        prometheus.package = packages.experimental.prometheus;
      };

      instances.flux-system.flux = {
        package = packages.experimental.flux;
        config = {
          imageReflectorController.enabled = true;
          imageAutomationController.enabled = true;
          sourceWatcher.enabled = true;
        };
      };

      # Flux installs the applications here.
      namespaces.web = { };
      namespaces.chart = { };
      namespaces.composed = { };
      instances.apps.podinfo.package = appsPackage;
    }
  ];
}
