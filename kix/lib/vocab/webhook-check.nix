# Build the Job that waits until an operator's admission webhooks answer, with
# its ServiceAccount, role, and ConfigMap (`kix.webhookCheck`).
{ lib }:

let
  inherit (import ../core/kind-decl.nix { inherit lib; }) crdVersionsOf;
  inherit (import ./container-env.nix { inherit lib; }) mkEnvVars;
  inherit (import ./mounts.nix { inherit lib; }) mount withMounts;
  imageRef = (import ./image.nix { inherit lib; }).ref;
in
# Callbacks receive `{ self, config, deps }`.
{
  # Return a list of `{ crd; spec; }`. The Job creates one custom resource of
  # each `crd` with a server-side dry run, so the API server stores nothing.
  # While a webhook with `failurePolicy: Fail` does not answer, the dry run
  # fails. A webhook with `failurePolicy: Ignore`, or one the operator has not
  # registered yet, does not make it fail.
  objects,
  # Return what the answer of the webhooks depends on, by name: the workload,
  # the Service, and the webhook configurations. The Job runs again when one
  # of them, or a CRD of `objects`, changes.
  rerunOn,
  # Return extra resources the Job must wait for.
  requires ? (_: [ ]),
  # Labels of the parts and of the Job's pod.
  labels ? null,
}:
{
  self,
  config,
  scope,
  deps,
  ...
}:
let
  inherit (scope.rbac) allow grant group;
  name = "${scope.instanceName}-webhook-check";
  ctx = {
    inherit self config deps;
  };
  allLabels = if labels == null then { "app.kubernetes.io/name" = name; } else labels;
  inherit (config.webhookCheck) image;

  # The names of a kind carry a dependency on its CRD. Drop it, because the
  # ConfigMap and the role need no CRD, and the Job depends on it through a
  # checksum.
  plain = builtins.unsafeDiscardStringContext;
  wanted = objects ctx;
  kinds = map (o: o.crd.manifest.spec.names.kind) wanted;
  problem =
    if wanted == [ ] then
      "returns no custom resource"
    else if lib.any (o: o.crd.manifest.kind != "CustomResourceDefinition") wanted then
      "has a `crd` that scope.mkCRD did not build, so the Job cannot read its names"
    else if lib.unique kinds != kinds then
      "returns two custom resources of one kind"
    else
      null;
  checked =
    if problem != null then
      scope.fail {
        message = "`objects` of kix.webhookCheck ${problem}.";
        fix = "Return one `{ crd; spec; }` for each kind that the webhooks handle, with a `crd` from scope.mkCRD.";
      }
    else
      wanted;
  tried = map (
    { crd, spec }:
    let
      crdSpec = crd.manifest.spec;
      group = plain crdSpec.group;
      kind = plain crdSpec.names.kind;
      clusterScoped = crdSpec.scope == "Cluster";
    in
    {
      inherit crd group clusterScoped;
      plural = plain crdSpec.names.plural;
      file = "${lib.toLower kind}.json";
      object = {
        apiVersion = "${group}/${plain (crdVersionsOf crdSpec).version}";
        inherit kind spec;
        # A fixed name fails the dry run when an object of that name exists.
        metadata = {
          generateName = "${name}-";
        }
        // lib.optionalAttrs (!clusterScoped) { namespace = scope.namespaceName; };
      };
    }
  ) checked;

  mkRoles =
    if lib.any (t: t.clusterScoped) tried then
      scope.rbac.mkClusterRoleSet scope
    else
      scope.rbac.mkRoleSet scope;
in
{
  webhookCheckServiceAccount = scope.mkResource {
    apiVersion = "v1";
    kind = "ServiceAccount";
    inherit name;
    labels = allLabels;
    extra.automountServiceAccountToken = true;
  };

  # A dry-run create needs the create verb.
  webhookCheckRole = mkRoles {
    subjects = [
      {
        kind = "ServiceAccount";
        name = self.webhookCheckServiceAccount.out.name;
        namespace = scope.namespaceName;
      }
    ];
    labels = allLabels;
    roles.${name} = grant (map (t: allow [ "create" ] (group t.group [ t.plural ]).${t.plural}) tried);
  };

  webhookCheckManifest = scope.mkResource {
    apiVersion = "v1";
    kind = "ConfigMap";
    inherit name;
    labels = allLabels;
    data = builtins.listToAttrs (map (t: lib.nameValuePair t.file (builtins.toJSON t.object)) tried);
  };

  webhookCheck =
    {
      inherit name;
      labels = allLabels;
      requires = requires ctx ++ builtins.attrValues self.webhookCheckRole;
      spec = {
        # The kubelet restarts the container with a growing delay (10 s
        # doubling to 5 min), so eight attempts span about 15 minutes.
        backoffLimit = 8;
        template = {
          metadata = {
            labels = allLabels;
            # A Job's pod template is immutable, so a deploy replaces the Job
            # when one of these hashes changes.
            annotations =
              lib.mapAttrs' (part: r: lib.nameValuePair "checksum/${part}" r.out.contentHash) (rerunOn ctx)
              // {
                "checksum/crd" = lib.concatMapStringsSep "-" (t: t.crd.out.contentHash) tried;
              };
          };
          spec = {
            restartPolicy = "OnFailure";
            serviceAccount = self.webhookCheckServiceAccount;
            enableServiceLinks = false;
            # The image's default user is root; kubectl needs none.
            securityContext = {
              runAsNonRoot = true;
              runAsUser = 65532;
              runAsGroup = 65532;
              seccompProfile.type = "RuntimeDefault";
            };
            containers = [
              (
                {
                  name = "webhook-check";
                  image = imageRef image;
                  args = [
                    "create"
                    "--dry-run=server"
                    "--output=name"
                  ]
                  ++ map (t: "--filename=/check/${t.file}") tried;
                  # kubectl writes its discovery cache under $HOME.
                  env = mkEnvVars { HOME = "/tmp"; };
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    capabilities.drop = [ "ALL" ];
                    readOnlyRootFilesystem = true;
                  };
                  # A ResourceQuota on requests or limits refuses a pod that
                  # does not set them, and the custom resources of the
                  # operator wait for this Job.
                  resources = {
                    requests = {
                      cpu = "10m";
                      memory = "32Mi";
                    };
                    limits = {
                      cpu = "200m";
                      memory = "128Mi";
                    };
                  };
                }
                // lib.optionalAttrs (image.pullPolicy != null) { imagePullPolicy = image.pullPolicy; }
              )
            ];
          };
        };
      };
    }
    |> withMounts [
      (mount.emptyDir {
        name = "tmp";
        mountPath = "/tmp";
      })
      (mount.configMap self.webhookCheckManifest {
        mountPath = "/check";
        readOnly = true;
      })
    ]
    |> scope.mkJob;
}
