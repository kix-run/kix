# Flux's CustomResourceDefinitions, by kind. Those of an optional controller are there
# only while it is enabled.

{
  self,
  config,
  scope,
  lib,
  ...
}:
let
  inherit (import ./release.nix) controllers;
  ns = scope.namespaceName;

  docs = map (file: builtins.fromJSON (builtins.readFile ./crds/${file})) (
    builtins.attrNames (lib.filterAttrs (file: _: lib.hasSuffix ".json" file) (builtins.readDir ./crds))
  );

  # Flux deletes what it deployed for the object along with it, and that can
  # include volumes (finalizerShouldDeleteResources in kustomize-controller,
  # reconcileDelete in helm-controller, and finalizeReferences, which deletes
  # namespaces, in source-watcher).
  deletesWhatItDeployed = {
    Kustomization =
      cr:
      let
        spec = cr.spec or { };
        policy = spec.deletionPolicy or "MirrorPrune";
      in
      !(spec.suspend or false)
      && (if policy == "MirrorPrune" then spec.prune or false else policy != "Orphan");
    HelmRelease = cr: !(cr.spec.suspend or false);
    ArtifactGenerator = cr: cr.spec.managedNamespaces.prune or false;
  };

  # The controller of each kind. It also connects to the address that the
  # object's `spec` names, such as a Git server in the cluster. source-watcher
  # or another program writes an ExternalArtifact.
  controllerOf = {
    Alert = "notificationController";
    Provider = "notificationController";
    Receiver = "notificationController";
    ArtifactGenerator = "sourceWatcher";
    Bucket = "sourceController";
    ExternalArtifact = "sourceWatcher";
    GitRepository = "sourceController";
    HelmChart = "sourceController";
    HelmRepository = "sourceController";
    OCIRepository = "sourceController";
    HelmRelease = "helmController";
    ImagePolicy = "imageReflectorController";
    ImageRepository = "imageReflectorController";
    ImageUpdateAutomation = "imageAutomationController";
    Kustomization = "kustomizeController";
  };

  # These two kinds have no status.
  settingsOnly = [
    "Alert"
    "Provider"
  ];

  enabled = key: config.${key}.enabled or true;

  # kustomize-controller and helm-controller watch this kind, so it is there
  # without source-watcher too.
  installed = kind: kind == "ExternalArtifact" || enabled controllerOf.${kind};

  # image-automation-controller pushes to the address of a GitRepository.
  callersOf =
    kind: key:
    if kind == "GitRepository" && enabled "imageAutomationController" then
      scope.selectorLabels
    else
      { app = controllers.${key}.name; };

  # Flux does not work on a suspended object, so its Ready condition stays as it
  # was, or is never set. A deploy then waits only for the field itself.
  suspended = {
    path = "/spec/suspend";
    equals = "true";
    observedGeneration = false;
  };
  withSuspend =
    crd:
    crd
    // {
      out = crd.out // {
        mkCR =
          consumer: args:
          crd.out.mkCR consumer (
            lib.optionalAttrs (args.spec.suspend or false) { readiness = suspended; } // args
          );
      };
    };
in
{
  crds = lib.listToAttrs (
    map (
      doc:
      let
        inherit (doc.spec.names) kind;
        key = controllerOf.${kind};
      in
      lib.nameValuePair kind (
        withSuspend (
          scope.mkCRD (
            {
              inherit (doc) spec;
              # `flux check` finds the definitions by this label.
              labels."app.kubernetes.io/part-of" = "flux";
              controller = if enabled key then self.${key} else null;
              holdsData = deletesWhatItDeployed.${kind} or false;
              factBehavior = {
                endpoint = "terminate";
                podSelector = callersOf kind key;
                podNamespace = ns;
              };
            }
            // lib.optionalAttrs (!builtins.elem kind settingsOnly) {
              readiness = {
                condition = {
                  type = "Ready";
                  status = "True";
                };
              }
              # Stalled says that only a change of the object helps. A HelmRelease
              # also leaves it when its chart changes, so it is not in the list.
              // lib.optionalAttrs (kind != "HelmRelease") {
                failed = [
                  {
                    condition = {
                      type = "Stalled";
                      status = "True";
                    };
                  }
                ];
              };
            }
          )
        )
      )
    ) (builtins.filter (doc: installed doc.spec.names.kind) docs)
  );
}
