# The Flux release, and what differs between its controllers.
#
# Each controller has a version of its own. The install manifest of the
# release (crds/sources.txt) names the seven versions that belong together,
# so move them all with `release`.

let
  # meta.version and out.version read this. crds/sources.txt and
  # rbac/sources.txt name the same tag.
  release = "v2.10.2";

  # A file server starts on the elected leader only, and readiness waits for
  # the election (main.go, "leader-election" check), so a second pod would
  # never become ready. The files are in the pod's own volume.
  servesFiles =
    controller:
    "${controller} serves its files from the elected leader alone and reports other replicas as not ready.";
in
{
  inherit release;

  # By option name. `name` is the Deployment's, which Flux's own commands and
  # an installation by Helm use as well.
  #
  #   artifacts     it serves files to the others, from the volume `data`
  #   singleReplica why it cannot have a standby
  #   data          it keeps files in the volume `data`, and a new pod makes
  #                 them again
  #   grace         terminationGracePeriodSeconds, as in the install manifest
  controllers = {
    sourceController = {
      name = "source-controller";
      tag = "v1.10.3";
      digest = "sha256:bd319b86a104e1e9ead3b72031f6c34effb667d05392e5ac6dda2b3ada53637d";
      what = "fetches Git repositories, OCI artifacts, Helm repositories and charts, and buckets, and serves them to the other controllers";
      artifacts = true;
      singleReplica = servesFiles "source-controller v1.10.3";
      cpuRequest = "50m";
      grace = 10;
    };
    kustomizeController = {
      name = "kustomize-controller";
      tag = "v1.10.3";
      digest = "sha256:1602681c9415de22d3dd9164b9e12713716e82856e1010c383b5f6dd3d5ccf4d";
      what = "applies the manifests that Kustomization resources name";
      cpuRequest = "100m";
      grace = 60;
    };
    helmController = {
      name = "helm-controller";
      tag = "v1.7.3";
      digest = "sha256:c242ddc0cc273b3c9c40081e67245c5f3e943f24276792938a3185418f9d4ebd";
      what = "installs and upgrades the charts that HelmRelease resources name";
      cpuRequest = "100m";
      # It finishes a running Helm action before it stops.
      grace = 600;
    };
    notificationController = {
      name = "notification-controller";
      tag = "v1.10.2";
      digest = "sha256:74d21c931e072ab5ec8880f4b83a1cc3d243e530b20633183deea125a1069098";
      what = "sends the events of the other controllers to chat and Git providers, and starts a reconciliation when a Receiver's webhook is called";
      cpuRequest = "100m";
      grace = 10;
    };
    imageReflectorController = {
      name = "image-reflector-controller";
      tag = "v1.3.1";
      digest = "sha256:2b9bc474a0f806353e2367fad5cb1e05962c8c8f697979201446aa612b4cc532";
      what = "scans image registries for new tags (ImageRepository, ImagePolicy)";
      optional = true;
      data = true;
      cpuRequest = "100m";
      grace = 10;
    };
    imageAutomationController = {
      name = "image-automation-controller";
      tag = "v1.3.1";
      digest = "sha256:63408d2ee35a1203d744561d8944dffed3d2c29c9dc18d99f82e1f2551675853";
      what = "commits new image tags to Git (ImageUpdateAutomation)";
      optional = true;
      cpuRequest = "100m";
      grace = 10;
    };
    sourceWatcher = {
      name = "source-watcher";
      tag = "v2.3.2";
      digest = "sha256:3246d3c0fb6472bddbd9d4c6d85c1c547496ba0528af3b1b155cbde6ad47f48c";
      what = "composes and splits artifacts (ArtifactGenerator)";
      optional = true;
      artifacts = true;
      singleReplica = servesFiles "source-watcher v2.3.2";
      cpuRequest = "50m";
      grace = 10;
    };
  };
}
