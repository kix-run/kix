# Build every object a scope or a hook seals. `sealWith` is the one sealing
# path: it checks the builder call (`accept`, `needs`, names, placement),
# renders a ServiceAccount's cloud identity, and calls `mkResource`.
#
# Every pod workload ends in `checkAndSealWorkload`, which runs one list of pod
# checks on the workload as it will be sealed, then `sealWorkload`. The typed
# builders (`mkDeployment`, `mkStatefulSet`, `mkDaemonSet`, `mkJob`,
# `mkCronJob`) first shape the pod template in `shapeWorkload`.
# `mkHelmWorkload` enters with the object a chart rendered. `sealWorkload` is
# the only place that adds dependencies to a workload before its seal: edge
# analysis, the DNS dependency, the workload interceptors, their `spec` and
# `podSpec` fields, and the `requires` splice, in that order.
#
# Each sealed resource keeps what the build needs outside its manifest under
# `_build`. This file adds `builtBy`, `needs`, `accept`, and `cloudIdentity`
# in `sealWith`, and `injectedResources`, `fromChart`, `hookMarks`,
# `availability`, `replicasPerDomain`, and `surge` in `sealWorkload`. Add a field with
# `_build // { ... }`, never by replacing the record. `emitFor` gives a hook
# its `ctx.emit`, which writes `kix.run/derived-by`, and the package
# builders refuse that annotation.

{ lib, k8s }:

let
  inherit (import ../core/error.nix { inherit lib; }) named ownWarnings;
  inherit (import ../core/util.nix { inherit lib; }) reasonSentence;
  kixAnnotations = import ../core/annotations.nix;
  kixKeys = kixAnnotations.keys;
  availabilityLib = import ../core/availability.nix { inherit lib; };
  workloadKinds = import ../core/workload-kinds.nix { inherit lib; };
  podSpecLib = import ../core/pod-spec.nix { inherit lib; };
  podSecurity = import ../eval/pod-security.nix { inherit lib; };
  approvals = import ../eval/approvals.nix { inherit lib; };
  cloudIdentityLib = import ../vocab/cloud-identity.nix { inherit lib; };
  scorecard = import ../scorecard.nix { inherit lib; };
  inherit (k8s) clusterScoped;
in
{
  mkBuilders =
    {
      instanceName,
      namespaceName,
      # The namespace of the instance itself. `namespaceName` differs from it
      # in a scope from `scope.forNamespace`.
      homeNamespaceName,
      namespaceResource,
      clusterLabels,
      clusterDomain,
      instanceLabels,
      selectorLabels,
      workloadSelectors,
      validators,
      edgeAnalysis,
      # What the instance's alert rules are applied after (`eval/instance.nix`).
      programs,
      workloadInterceptors,
      peekedPackageMeta,
      clusterCtx,
      availability,
      # Overrides keyed by "group/Kind" take precedence over CRD declarations
      # and also cover custom resources without typed builders.
      factBehaviorOverrides ? { },
      # scopeObj is the enclosing mkScope fixpoint. Access it only from lazy
      # interceptor and mkCR paths to avoid recursion while building the scope.
      scopeObj,
      # Return the hook emitter (`emitFor`) of the same instance building
      # into another namespace: `namespace -> hook name -> emitter`.
      emitInNamespace,
      # `<namespace>/<instance>` of the instance this scope builds for. Every
      # sealed resource carries it as `_build.builtBy`, outside the manifest, so the
      # cluster can list a resource that several instances hold under the one
      # that built it.
      builtBy,
      # Stop evaluation with an error naming this scope's home instance and
      # its package. Every error a builder raises goes through it.
      fail,
    }:
    rec {
      # Workload kinds must use their typed builders so pod validation, edge
      # analysis, and workload interceptors run before sealing. sealWorkload
      # calls sealResource after that processing.
      inherit (workloadKinds) builderFor;
      checkNotRawWorkload =
        args:
        let
          kind = args.kind or "";
        in
        if builderFor ? ${kind} then
          fail {
            message =
              "${kind} '${args.name or "?"}' is built with scope.mkResource, which skips workload-specific processing: "
              + "pod validation, automatic replica placement and PodDisruptionBudgets, and network "
              + "policy dependencies.";
            fix = "Build it with ${builderFor.${kind}} instead (drop apiVersion and kind; keep the other attributes).";
          }
        else
          null;

      scopeMkResource =
        args:
        builtins.seq (checkNotRawWorkload args) (sealResource (args._builder or "scope.mkResource") args);

      # Fail when `args` sets `kix.run/derived-by`, through `annotations` or
      # through `extra`. Only a hook's emitter writes it.
      refuseDerivedBy =
        builder: args:
        let
          key = kixKeys.derivedBy;
        in
        if (args.annotations or { }) ? ${key} || (args.extra.metadata.annotations or { }) ? ${key} then
          fail {
            id = "K9375";
            message = "${builder} for ${args.kind or "?"} '${args.name or "?"}' sets the `${key}` annotation. Kix reserves this annotation for resources it generates automatically (such as network policies and PodDisruptionBudgets).";
            fix = "Remove `${key}` from `annotations` and `extra.metadata.annotations`. If this resource selects pods created at runtime by an operator or controller, set the `${kixKeys.operandOf}` annotation (or use `kix.operandPolicy` with `operandOf`) instead.";
          }
        else
          null;

      # Return `args` with `kix.run/derived-by` naming hook `derivedBy`, or
      # unchanged when `derivedBy` is null.
      withDerivedBy =
        derivedBy: args:
        if derivedBy == null then
          args
        else
          args
          // {
            annotations = (args.annotations or { }) // {
              ${kixKeys.derivedBy} = derivedBy;
            };
          };

      # Return the resource builders that hook `name` receives as
      # `ctx.emit`. Every object they build carries `kix.run/derived-by`
      # with the hook's name. The package's own scope has no such builders.
      emitFor = name: {
        mkResource =
          args:
          builtins.seq (checkNotRawWorkload args) (
            sealWith {
              builder = "ctx.emit.mkResource";
              derivedBy = name;
            } args
          );
        mkClusterResource = sealWith {
          builder = "ctx.emit.mkClusterResource";
          derivedBy = name;
          cluster = true;
        };
        inNamespace = nsName: {
          inherit (emitInNamespace nsName name) mkResource;
        };
      };

      # Fail when `args` sets an argument that `builder` sets itself and
      # would otherwise overwrite without a word. `fixes` maps each such
      # name to the way to get what the author wanted.
      refuseOwnArguments =
        builder: fixes: args:
        let
          given = builtins.filter (n: args ? ${n}) (builtins.attrNames fixes);
          first = builtins.head given;
        in
        if given == [ ] then
          null
        else
          fail {
            id = "K5421";
            message = "${builder} for ${args.kind or "?"} '${args.name or "?"}' sets `${first}` automatically and does not accept it as an argument.";
            fix = fixes.${first};
          };

      placementFixes = {
        namespace = "Remove `namespace`. To put this resource in another namespace, call the builder on `scope.forNamespace \"<namespace>\"`.";
        clusterDomain = "Remove `clusterDomain`. Set top-level `clusterDomain` in the cluster definition instead.";
      };

      workloadKindFixes = builder: {
        apiVersion = "Remove `apiVersion`. ${builder} sets it automatically.";
        kind = "Remove `kind`. To build another workload kind, call its builder, such as `scope.mkStatefulSet`.";
      };

      # `holdsData` is a fact about a kind, so it is declared once on the
      # kind's mkCRD or mkCRDRef and reaches each custom resource through mkCR.
      checkNoHoldsData =
        args:
        if args ? holdsData then
          fail {
            message = "${args.kind or "?"} '${args.name or "?"}' sets holdsData on one object. holdsData is declared once per kind.";
            fix = "Set holdsData on the scope.mkCRD or scope.mkCRDRef of the kind and build the resource with scope.mkCR. Kix decides whether a built-in object holds data from its shape.";
          }
        else
          null;

      # Check the `accept` argument of a call to `builder` and return its
      # entries (`scorecard.checkAcceptances`).
      checkAccept =
        builder: args:
        if !(args ? accept) then
          [ ]
        else
          scorecard.checkAcceptances {
            failWith = fail;
            subject = "${builder} for ${args.kind or "?"} '${args.name or "?"}'";
            inherit (args) accept;
            clusterRules = clusterCtx.config.scorecard.rules or { };
            ruleDefaults = clusterCtx.config.scorecard.ruleDefaults or { };
          };

      # The kinds whose `needs` holds `clusterAdmin`, the one reason they
      # take.
      clusterAdminKinds = [
        "ClusterRole"
        "ClusterRoleBinding"
      ];

      # Validate the shape of a builder call's `needs` and return it, or
      # `{ }` when the call has none. On a workload, each key names a
      # control from `podSecurity.controls` and holds the reason the
      # workload needs it. A control with values, such as `capabilities`,
      # may instead hold one reason per value. On a ClusterRole or
      # ClusterRoleBinding, the one key is `clusterAdmin`.
      checkNeeds =
        builder: args:
        let
          subject = "${builder} for ${args.kind or "?"} '${args.name or "?"}'";
          needs = args.needs;
          refuse =
            message: fix:
            fail {
              inherit message fix;
            };
          isReason = v: builtins.isString v && v != "";
          isRbac = builtins.elem (args.kind or null) clusterAdminKinds;
          allowed = if isRbac then [ "clusterAdmin" ] else podSecurity.controls;
          unknown = builtins.filter (k: !(builtins.elem k allowed)) (builtins.attrNames needs);
          badValues = builtins.filter (
            k:
            let
              v = needs.${k};
            in
            !(
              isReason v
              || (
                builtins.elem k podSecurity.keyedControls
                && builtins.isAttrs v
                && v != { }
                && builtins.all isReason (builtins.attrValues v)
              )
            )
          ) (builtins.attrNames needs);
        in
        if !(args ? needs) then
          { }
        else if !(workloadKinds.isPodKind args) && !isRbac then
          refuse "${subject} sets `needs`, which applies only to Kubernetes workloads and Pods (`Deployment`, `StatefulSet`, `DaemonSet`, `Job`, `CronJob`, `Pod`, `ReplicaSet`, and `ReplicationController`; got ${args.kind or "this kind"})." "Remove `needs` from this resource. Move it to the workload builder whose pods use these settings, or call `scope.createdPods` in `build` for pods an operator creates at runtime."
        else if !(builtins.isAttrs needs) then
          refuse "${subject}: `needs` must be an attribute set of reasons, got ${builtins.typeOf needs}." "Set `needs` to an attribute set mapping each pod setting to a reason, such as `needs = { hostPath = \"<reason>\"; };`."
        else if unknown != [ ] then
          refuse "${subject} sets unknown key `needs.${builtins.head unknown}`. Allowed keys for this resource: ${builtins.concatStringsSep ", " allowed}." "Use an allowed `needs` key, or remove `needs.${builtins.head unknown}`."
        else if badValues != [ ] then
          refuse "${subject}: `needs.${builtins.head badValues}` must be a non-empty reason string (or, for settings with values, a non-empty attribute set of non-empty reason strings)." "Set `needs.${builtins.head badValues}` to a non-empty string explaining why the pods need this setting${lib.optionalString (builtins.elem (builtins.head badValues) podSecurity.keyedControls) ", or map each value to its reason with `{ \"<value>\" = \"<reason>\"; }`"}."
        else
          needs;

      # Return the marker `scope.createdPods` puts in a package's build for
      # pods that run in the scope's namespace but that Kix never renders:
      # pods an operator creates, or pods people start by hand. `labels` are
      # labels those pods carry. A Service, network policy, or
      # PodDisruptionBudget in the namespace may select them, and the marker's
      # `out.labels` gives them to that selector. `needs` gives a reason for
      # each pod security control the pods use. Kix cannot read these pods,
      # so a control with values (a capability, a host path, a host port, a
      # volume type) names each value.
      createdPods =
        args:
        let
          keyed = podSecurity.keyedControls;
          isReason = v: builtins.isString v && v != "";
          refuse =
            message: fix:
            fail {
              message = "scope.createdPods: ${message}";
              inherit fix;
            };
          topKeys = if builtins.isAttrs args then builtins.attrNames args else [ ];
          strayTop = builtins.filter (
            k:
            !(builtins.elem k [
              "labels"
              "needs"
            ])
          ) topKeys;
          labels = args.labels or { };
          needs = args.needs or { };
          badLabels =
            if builtins.isAttrs labels then
              builtins.filter (k: !(builtins.isString labels.${k})) (builtins.attrNames labels)
            else
              [ ];
          names = if builtins.isAttrs needs then builtins.attrNames needs else [ ];
          unknown = builtins.filter (k: !(builtins.elem k podSecurity.controls)) names;
          wrong = builtins.filter (
            k:
            let
              v = needs.${k};
            in
            if builtins.elem k keyed then
              !(builtins.isAttrs v && v != { } && builtins.all isReason (builtins.attrValues v))
            else
              !(isReason v)
          ) names;
          example =
            k:
            if builtins.elem k keyed then
              "`needs.${k}.\"<${
                if k == "hostPath" then
                  "path"
                else if k == "hostPorts" then
                  "port"
                else
                  "value"
              }>\" = \"<reason>\";`"
            else
              "`needs.${k} = \"<reason>\";`";
        in
        if !(builtins.isAttrs args) then
          refuse "argument must be an attribute set, got ${builtins.typeOf args}." "Pass an attribute set with optional `labels` and `needs`, such as `{ labels = { app = \"runner\"; }; }`, `{ needs.privileged = \"<reason>\"; }`, or `{ }`."
        else if strayTop != [ ] then
          refuse "unknown key `${builtins.head strayTop}`. Allowed keys are `labels` and `needs`." (
            if builtins.elem (builtins.head strayTop) podSecurity.controls then
              "Move `${builtins.head strayTop}` under `needs`: `needs.${builtins.head strayTop} = ...;`."
            else
              "Remove `${builtins.head strayTop}`, or put pod labels under `labels` and pod security reasons under `needs`."
          )
        else if !(builtins.isAttrs labels) then
          refuse "`labels` must be an attribute set of strings, got ${builtins.typeOf labels}." "Set `labels` to an attribute set of pod labels, such as `{ app = \"runner\"; }`, or omit `labels`."
        else if badLabels != [ ] then
          refuse "`labels.${builtins.head badLabels}` must be a string." "Set `labels.${builtins.head badLabels}` to a string, or remove it."
        else if !(builtins.isAttrs needs) then
          refuse "`needs` must be an attribute set of reasons, got ${builtins.typeOf needs}." "Set `needs` to an attribute set such as `{ privileged = \"<reason>\"; }`, or omit `needs`."
        else if unknown != [ ] then
          refuse "unknown key `needs.${builtins.head unknown}`. Allowed keys in `needs`: ${builtins.concatStringsSep ", " podSecurity.controls}." "Replace `needs.${builtins.head unknown}` with one of the allowed keys, or remove it."
        else if needs != { } && namespaceName != homeNamespaceName then
          refuse "cannot set `needs` in namespace '${namespaceName}' from an instance in '${homeNamespaceName}'. This instance's `approve.createdPods` sets the Pod Security level for its own namespace only." "If these pods run in this instance's namespace, call `scope.createdPods` without `scope.forNamespace`. Otherwise, declare `needs` on an instance in the target namespace, or keep only `labels` here and set `namespaces.${namespaceName}.podSecurity` in the cluster definition."
        else if wrong != [ ] then
          refuse "invalid value for `needs.${builtins.head wrong}`. Kix has no pod spec to inspect here, so ${builtins.concatStringsSep ", " (map (k: "`${k}`") keyed)} must be non-empty attribute sets mapping each value to a non-empty reason string. Every other key takes a non-empty reason string." "Write ${example (builtins.head wrong)} with a non-empty reason, or remove the entry."
        else
          {
            _type = "kix-created-pods";
            namespace = namespaceName;
            inherit needs labels;
            out = { inherit labels; };
          };

      # Return the marker `scope.claim` puts in a package's build for a thing
      # outside Kubernetes that the instance manages, such as a database user.
      # The build fails when another instance claims the same `what`, unless
      # both give the same `value`. `fix` says what to change then.
      claim =
        {
          what,
          fix,
          value ? null,
        }:
        {
          _type = "kix-claim";
          inherit fix value;
          what = builtins.unsafeDiscardStringContext what;
        };

      # Return null, or fail when `needs` gives a reason for a control that
      # `manifest`'s pods do not use. A stale reason would explain a risk the
      # workload no longer takes.
      checkNeedsUsed =
        builder: args: needs: manifest:
        let
          used = podSecurity.needs manifest;
          controlsUsed = lib.unique (map (n: n.control) used);
          keysUsed = control: map podSecurity.keyOf (builtins.filter (n: n.control == control) used);
          unusedControls = builtins.filter (k: !(builtins.elem k controlsUsed)) (builtins.attrNames needs);
          # Keyed reasons for a control the pods use, naming a value they do
          # not use.
          unusedValues =
            lib.concatMap
              (
                control:
                map (key: "`${control}.\"${key}\"`") (
                  builtins.filter (key: !(builtins.elem key (keysUsed control))) (builtins.attrNames needs.${control})
                )
              )
              (
                builtins.filter (k: builtins.isAttrs needs.${k} && builtins.elem k controlsUsed) (
                  builtins.attrNames needs
                )
              );
          stale = map (c: "`${c}`") unusedControls ++ unusedValues;
        in
        if stale == [ ] then
          null
        else
          fail (
            {
              message = "${builder} for ${args.kind or "?"} '${args.name or "?"}' sets `needs` for ${builtins.concatStringsSep ", " stale}, but its pod spec does not use ${
                if builtins.length stale == 1 then "it" else "them"
              }.";
              fix = "Remove the unused `needs` entries, or guard them with `lib.optionalAttrs` under the same option condition that enables the pod setting.";
            }
            # The change record for image volumes, which need no approval.
            # One text for every volume type can be about them too.
            // lib.optionalAttrs (
              (needs.volumeTypes or { }) ? image
              || builtins.isString (needs.volumeTypes or null) && builtins.elem "volumeTypes" unusedControls
            ) { id = "K3522"; }
          );

      # Refuse `needs.clusterAdmin` on a ClusterRole or ClusterRoleBinding
      # that grants less than cluster-admin, so a stale reason cannot reach
      # the approval error.
      checkClusterAdminUsed =
        builder: args: manifest:
        if builtins.any (n: n.control == "clusterAdmin") (approvals.needsOf manifest) then
          null
        else
          fail {
            message = "${builder} for ${args.kind or "?"} '${args.name or "?"}' sets `needs.clusterAdmin`, but this resource does not bind `cluster-admin` or grant `*` on `apiGroups`, `resources`, and `verbs`.";
            fix = "Remove `needs.clusterAdmin`.";
          };

      # Seal `args` for `builder`, the builder the package called, such as
      # `scope.mkDeployment`.
      sealResource = builder: sealWith { inherit builder; };

      # Where a sealed object goes: its namespace, the fix for each argument
      # its placement sets, and the error id a bad name refuses with.
      placements = {
        namespaced = {
          namespace = namespaceResource;
          fixes = placementFixes;
          nameId = null;
        };
        cluster = {
          namespace = clusterScoped;
          fixes = placementFixes // {
            namespace = "Remove `namespace`. Cluster-scoped resources have no namespace.";
          };
          nameId = "K5984";
        };
      };

      # Seal `args` for `builder`, in this scope's namespace, or with
      # `cluster` as a cluster-scoped object. With `derivedBy`, the hook of
      # that name built it, and the manifest says so. Every object a scope
      # builds or a hook emits is sealed here.
      sealWith =
        {
          builder,
          derivedBy ? null,
          cluster ? false,
        }:
        {
          labels ? { },
          ...
        }@args:
        let
          placement = if cluster then placements.cluster else placements.namespaced;
          behavior = resolveFactBehavior args;
          # A terminating custom resource represents pods that connect to
          # endpoints, so order it after DNS when a DNS provider exists.
          dnsRequires = lib.optional (
            behavior != null && behavior.endpoint == "terminate" && edgeAnalysis.dnsRoot != null
          ) edgeAnalysis.dnsRoot;
          loadBalancerWarnings = validators.checkLoadBalancer args;
          metricsApiWarnings = validators.checkHorizontalPodAutoscaler args;
          # A cloud identity that `kix.cloudIdentity.use` bound to these
          # arguments, rendered through the mechanism of the cluster's
          # `cloudIdentity` provider. The resource depends on the provider,
          # so a webhook that Kix deploys comes first.
          identity = args._cloudIdentity or null;
          identityProvider = (clusterCtx.findRoleProvider or (_: null)) "cloudIdentity";
          rendered = cloudIdentityLib.render {
            inherit identity;
            provider = identityProvider;
          };
          identityArgs =
            if identity == null then
              { }
            else if rendered.problem != null then
              fail rendered.problem
            else
              {
                annotations = (args.annotations or { }) // rendered.serviceAccountAnnotations;
                requires = (args.requires or [ ]) ++ [ identityProvider.root ];
              };
          # A LoadBalancer Service depends on the controller that serves its
          # class, so a prune deletes the Service, and with it the load
          # balancer, before that controller. The edge goes in `extraDeps`,
          # because the warnings about `requires` are for what a package wrote.
          classProvider = validators.loadBalancerClassProvider args;
          classArgs = lib.optionalAttrs (classProvider != null) {
            extraDeps = (args.extraDeps or [ ]) ++ [ classProvider.root ];
          };
          # An alert that no target answers is also true for a program that
          # never ran, so the rules come after the instance's programs. A first
          # deploy that stops before them then leaves no rule.
          alertArgs = lib.optionalAttrs (builtins.elem (args.kind or null) workloadKinds.alertRuleKinds) {
            extraDeps = (args.extraDeps or [ ]) ++ programs;
          };
          sealedArgs = withDerivedBy derivedBy (args // classArgs // alertArgs // identityArgs);
          accepted = checkAccept builder args;
          needs = checkNeeds builder args;
          # Check the reasons against the object only when it is emitted, as
          # `withChecks` does, so reading the manifest cannot recurse.
          checkNeedsAgainst =
            manifest:
            if builtins.elem (args.kind or null) clusterAdminKinds then
              checkClusterAdminUsed builder args manifest
            else
              checkNeedsUsed builder args needs manifest;
          resourceArgs =
            removeAttrs sealedArgs [
              "labels"
              "_cloudIdentity"
              "_builder"
              "accept"
              "needs"
            ]
            // {
              inherit (placement) namespace;
              inherit clusterDomain;
              labels = clusterLabels // instanceLabels // labels;
              factBehavior = behavior;
              requires = (sealedArgs.requires or [ ]) ++ dnsRequires;
            };
        in
        builtins.seq (refuseOwnArguments builder placement.fixes args) (
          builtins.seq (refuseDerivedBy builder args) (
            builtins.seq (checkNoHoldsData args) (
              builtins.seq
                (builtins.deepSeq [ accepted needs ] (validators.checkResourceName { id = placement.nameId; } args))
                (
                  builtins.seq loadBalancerWarnings (
                    builtins.seq metricsApiWarnings (
                      let
                        res = k8s.mkResourceFor {
                          inherit builder fail;
                        } resourceArgs;
                      in
                      res
                      // lib.optionalAttrs (needs != { }) {
                        outPath = builtins.seq (checkNeedsAgainst res.rawManifest) res.outPath;
                      }
                      // {
                        _build = res._build // {
                          inherit builtBy;
                          # The reasons the builder call gave in `needs`.
                          # `eval/instance.nix` joins them to the controls
                          # read from the pods.
                          inherit needs;
                          # The checked `accept` entries of the builder
                          # call. `eval/instance.nix` matches them against
                          # the object's scorecard findings.
                          accept = accepted;
                          # The pod labels, restart stamp, credential
                          # egress, and the mechanism's facts about pods of
                          # a ServiceAccount bound with
                          # `kix.cloudIdentity.use`, or null. The workload
                          # pipeline reads it from the pod's ServiceAccount.
                          cloudIdentity =
                            if identity == null then
                              null
                            else
                              {
                                # The dependency that holds the identity, or null.
                                inherit (identity) dependency;
                                inherit (rendered)
                                  podLabels
                                  stamp
                                  egress
                                  podCheck
                                  servesHostNetwork
                                  description
                                  ;
                              };
                        };
                        # Warnings raised while building the resource, outside the
                        # manifest. `eval/instance.nix` collects them from the
                        # instance's parts into its warnings.
                        _warnings = res._warnings ++ ownWarnings (loadBalancerWarnings ++ metricsApiWarnings);
                      }
                    )
                  )
                )
            )
          )
        );

      # Prefer the cluster's "group/Kind" override, then the resource's own
      # `factBehavior`, then the one its kind record declares. The override
      # also covers untyped custom resources.
      resolveFactBehavior =
        args:
        let
          apiVersion = args.apiVersion or "";
          group = if lib.hasInfix "/" apiVersion then builtins.head (lib.splitString "/" apiVersion) else "";
          key = "${group}/${args.kind or ""}";
          own = args.factBehavior or null;
        in
        factBehaviorOverrides.${key} or (if own != null then own else args._crd.factBehavior or null);

      scopeMkClusterResource =
        args:
        sealWith {
          builder = args._builder or "scope.mkClusterResource";
          cluster = true;
        } args;

      # Return pod spec `templateSpec` unchanged, or fail when its
      # `serviceAccount` is not a ServiceAccount resource. Kubernetes still
      # reads a string `serviceAccount` as a deprecated alias of
      # `serviceAccountName`, so pod specs copied from upstream may carry one.
      # Kix reads the field as a resource, so a string must stop here with a
      # fix rather than fail later on an attribute lookup.
      checkServiceAccountField =
        subject: templateSpec:
        let
          sa = templateSpec.serviceAccount or null;
        in
        if sa == null || (builtins.isAttrs sa && sa ? out.name) then
          templateSpec
        else
          fail {
            message = "${subject} sets `serviceAccount` to ${
              if builtins.isString sa then "the string \"${sa}\"" else "a value of type `${builtins.typeOf sa}`"
            }, but `serviceAccount` expects a built ServiceAccount resource.";
            fix = "Pass a ServiceAccount resource as `serviceAccount` (for example, `serviceAccount = self.sa;`), or pass the account name as `serviceAccountName`.";
          };

      _expandServiceAccount =
        templateSpec:
        if !(templateSpec ? serviceAccount) then
          templateSpec
        else
          let
            sa = templateSpec.serviceAccount;
            saNs =
              if (sa.namespace._type or "") == "k8s-cluster-scoped" then null else sa.namespace.name or null;
            existingKix = templateSpec._kix or { };
          in
          if sa == null then
            removeAttrs templateSpec [ "serviceAccount" ]
          else
            (removeAttrs templateSpec [ "serviceAccount" ])
            // {
              serviceAccountName = sa.out.name;
              _kix =
                existingKix
                // lib.optionalAttrs (saNs != null) {
                  serviceAccountNamespace = saNs;
                };
            };

      _expandHeadlessService =
        spec:
        if !(spec ? headlessService) then
          spec
        else
          let
            svc = spec.headlessService;
            svcNs =
              if (svc.namespace._type or "") == "k8s-cluster-scoped" then null else svc.namespace.name or null;
          in
          if svc == null then
            removeAttrs spec [ "headlessService" ]
          else if (svc._type or "") != "k8s-resource" || svc.kind or "" != "Service" then
            fail {
              message = "mkStatefulSet headlessService must be a Service resource (got ${svc._type or "non-resource"}, kind=${svc.kind or "?"}).";
            }
          else if svcNs != null && svcNs != namespaceName then
            fail {
              message = "StatefulSet headlessService '${svc.name}' is in namespace \"${svcNs}\" but the StatefulSet is in namespace \"${namespaceName}\".";
            }
          else
            (removeAttrs spec [ "headlessService" ])
            // {
              # Keep serviceName free of string context. A dependency from the
              # Service back to this StatefulSet would otherwise recurse.
              serviceName = svc.name;
            };

      # Seal a workload `checkAndSealWorkload` has checked: run edge
      # analysis and the workload interceptors, merge their pod spec fields
      # and requirements, and seal it with `sealResource`.
      sealWorkload =
        {
          workloadInput,
          workloadKind,
          selector,
          hostNetwork,
          # Highest availability level this workload supports (checked by
          # workloadCeilingOf), or null.
          workloadCeiling,
          # Why the workload cannot run above `workloadCeiling`, or null.
          workloadCeilingReason,
          # The builder call's checked `replicasPerDomain` and `surge`
          # arguments (`placementArgsOf`), each null when unset.
          placementArgs,
          # Credential egress of the pod's cloud identity
          # (`cloudIdentityLib.forPod`).
          cloudIdentityEgress,
          # Builder the package called, named in errors about its arguments.
          builder,
          # True for an object a Helm chart rendered. Chart templates can drop
          # the address facts of the values they interpolate, so edge
          # analysis counts every Service the workload names as a connection.
          fromChart,
          # Context-carrying values the workload connects to, read by edge
          # analysis in addition to the workload itself.
          networkDeps,
        }:
        let
          # Apply a builder ceiling to this workload only. Keep the package's
          # availability argument unchanged because other workloads in the
          # same package may support the requested level.
          capped =
            workloadCeiling != null
            && availabilityLib.rank availability.level > availabilityLib.rank workloadCeiling;
          packageCeiling = availability.ceiling or null;
          # The lower of the builder and package ceilings. On a tie the
          # package is named, because a partsOverlays entry that drops the
          # builder's availability.max still leaves the package ceiling.
          builderIsLower =
            workloadCeiling != null
            && (
              packageCeiling == null || availabilityLib.rank workloadCeiling < availabilityLib.rank packageCeiling
            );
          effectiveCeiling = if builderIsLower then workloadCeiling else packageCeiling;
          ceilingReason =
            if builderIsLower then workloadCeilingReason else availability.ceilingReason or null;
          ceilingFrom =
            if builderIsLower then
              "builder"
            else if packageCeiling != null then
              "package"
            else
              null;
          # The core availability checks read `ceiling` and `ceilingFrom`
          # after sealing, so they are set whether or not the builder
          # ceiling caps.
          workloadAvailability =
            (
              if capped then
                availability
                // {
                  level = workloadCeiling;
                  capped = true;
                  warnings = [ ];
                }
              else
                availability
            )
            // {
              ceiling = effectiveCeiling;
              inherit ceilingFrom ceilingReason;
            };
          cappedConsequence =
            {
              none = "is a single point of failure: a pod crash, a rolling update, or a node loss causes downtime";
              pod = "does not survive the loss of its node";
              node = "does not survive the loss of a zone";
            }
            .${workloadCeiling} or "";
          workloadObject = {
            kind = workloadKind;
            name = builtins.unsafeDiscardStringContext (workloadInput.name or "?");
          };
          # The workload's `replicasPerDomain` and `surge`: the instance's
          # entry for the object, or else the builder call's argument.
          placement = availabilityLib.placementOf (
            placementArgs
            // {
              inherit availability;
              kind = workloadKind;
              name = workloadInput.name or workloadInput.metadata.name or "?";
            }
          );
          ceilingWarnings = lib.optional capped {
            rule = "library.availabilityCapped";
            object = workloadObject;
            message =
              "${workloadKind} '${workloadInput.name or "?"}' supports at most "
              + "\"${workloadCeiling}\" availability (the package sets `availability.max` on it). "
              + "Kix runs this workload at \"${workloadCeiling}\" instead of \"${availability.level}\", so it ${cappedConsequence}. "
              + lib.optionalString (workloadCeilingReason != null) "${reasonSentence workloadCeilingReason} "
              + "Other workloads in this instance still run at \"${availability.level}\". "
              + "To run the whole instance at \"${workloadCeiling}\" and silence this warning, set `availability = \"${workloadCeiling}\";` on the instance.";
          };
          edgeReport = edgeAnalysis.edgesFor {
            inherit workloadInput networkDeps;
            conservative = fromChart;
          };
          edges = edgeReport.edges;
          # Use conservative connection evidence for DNS ordering so Helm
          # workloads whose address facts were lost still wait for DNS.
          dnsDeps =
            if edgeReport.dnsEdges != [ ] && edgeAnalysis.dnsRoot != null then
              [ edgeAnalysis.dnsRoot ]
            else
              [ ];
          interceptorResults = map (
            interceptor:
            interceptor {
              inherit
                workloadInput
                workloadKind
                selector
                hostNetwork
                edges
                emitFor
                instanceName
                namespaceName
                cloudIdentityEgress
                ;
              inherit (edgeAnalysis) serviceRegistry serviceRefRegistry;
              packageMeta = peekedPackageMeta;
              cluster = clusterCtx;
              availability = workloadAvailability;
              inherit (placement) replicasPerDomain surge;
            }
          ) workloadInterceptors;
          interceptorRequires = builtins.concatMap (r: r.requires or [ ]) interceptorResults;
          interceptorResources = builtins.concatMap (r: r.resources or [ ]) interceptorResults;
          interceptorWarnings = builtins.concatMap (r: r.warnings or [ ]) interceptorResults;
          interceptorMarks = builtins.foldl' (acc: r: acc // (r.marks or { })) { } interceptorResults;
          # Merge interceptor podSpec fields into the pod spec, at the path
          # `core/workload-kinds.nix` gives for the kind, before sealing so
          # they affect the workload identity. Author fields override
          # interceptor fields; an earlier interceptor wins conflicts between
          # interceptors.
          interceptorPodSpec = builtins.foldl' (acc: r: (r.podSpec or { }) // acc) { } interceptorResults;
          # Workload spec fields from the interceptors, such as a Deployment's
          # `strategy`, merged the same way below `spec`.
          interceptorSpec = builtins.foldl' (acc: r: (r.spec or { }) // acc) { } interceptorResults;
          # An author value that only restates the Kubernetes default (null,
          # `{ }`, or a `RollingUpdate` strategy with no `rollingUpdate`)
          # leaves a field an interceptor sets to the interceptor.
          restatesDefault =
            name: value:
            value == null || value == { } || (name == "strategy" && value == { type = "RollingUpdate"; });
          overInterceptor =
            fromInterceptors: author:
            fromInterceptors
            // lib.filterAttrs (
              name: value: !(fromInterceptors ? ${name} && restatesDefault name value)
            ) author;
          specWithInterceptors = overInterceptor interceptorSpec workloadInput.spec;
          # The path below `spec` to the pod spec.
          podSpecPath = builtins.tail (workloadKinds.templatePathOf workloadKind) ++ [ "spec" ];
          mergeAt =
            path: obj:
            if path == [ ] then
              overInterceptor interceptorPodSpec obj
            else
              obj
              // {
                ${builtins.head path} = mergeAt (builtins.tail path) (obj.${builtins.head path} or { });
              };
          # Keep the conditional merge inside spec. Selecting between whole
          # workload values here would force interceptors when rawSelector is
          # read, which can recurse through ConfigMap and Service references.
          patchedInput = workloadInput // {
            spec =
              if interceptorPodSpec == { } then
                specWithInterceptors
              else
                mergeAt podSpecPath specWithInterceptors;
          };
          # Preserve dependency order: author requirements, interceptor
          # requirements, then DNS. kix.run/depends-on retains list order, so
          # changing it changes the manifest identity.
          workload = sealResource builder (
            patchedInput
            // {
              requires = (workloadInput.requires or [ ]) ++ interceptorRequires ++ dnsDeps;
            }
          );
        in
        # Keep the warnings in their own attribute so reading rawSelector does
        # not force edge analysis. Edge analysis may traverse a dependency
        # whose Service selector reads this workload's rawSelector, causing
        # recursion. The instance reads `_warnings` after the parts fixpoint,
        # as it reads `_build.injectedResources`.
        workload
        // {
          _warnings =
            (workload._warnings or [ ])
            ++ map (named "library.hookWarning") interceptorWarnings
            ++ ownWarnings (
              ceilingWarnings
              ++ map (message: {
                rule = "library.serviceReferenceWithoutAddress";
                object = workloadObject;
                inherit message;
              }) edgeReport.warnings
            );
          rawSelector = selector;
          _build = workload._build // {
            injectedResources = interceptorResources;
            inherit fromChart;
            # Each interceptor's marks under its hook name, which the
            # instance processor of the same name reads as `ctx.marksOf`.
            hookMarks = interceptorMarks;
            # The resolved level and ceiling the core availability checks
            # read after sealing.
            availability = workloadAvailability;
            inherit (placement) replicasPerDomain surge;
          };
        };

      # Validate the `availability` argument of a workload builder and return its
      # `max` ceiling, or null when unset.
      workloadCeilingOf =
        kind: attrs:
        let
          subject = "${kind} '${attrs.name or "?"}'";
          a = attrs.availability;
          unknown = builtins.attrNames (
            removeAttrs a [
              "max"
              "reason"
            ]
          );
        in
        if !(attrs ? availability) then
          null
        else if kind == "DaemonSet" then
          fail {
            message = "${subject} sets availability, but a DaemonSet runs one pod per node, so availability.max has no effect on it.";
            fix = "Remove it.";
          }
        else if !builtins.isAttrs a then
          fail {
            message = "${subject} availability is a ${builtins.typeOf a}.";
            fix = "Write availability.max = \"<level>\".";
          }
        else if unknown != [ ] then
          fail {
            message = "${subject} availability has unknown attribute(s): ${lib.concatStringsSep ", " unknown}.";
            fix = "Use only `max` and `reason` in availability.";
          }
        else if (a.max or null) == null then
          null
        else if a ? reason && !availabilityLib.isReason a.reason then
          fail {
            message =
              if builtins.isString a.reason then
                "${subject} availability.reason cannot be empty or whitespace."
              else
                "${subject} availability.reason must be a string, got ${builtins.typeOf a.reason}.";
            fix = "Set availability.reason to a sentence explaining why this workload cannot run at a higher level, for example `availability.reason = \"Only one pod can write to the SQLite database at a time.\";`.";
          }
        else
          availabilityLib.checkCeiling {
            value = a.max;
            inherit fail;
            what = "${subject} availability.max";
          };

      # Validate the `replicasPerDomain` and `surge` arguments of a call to
      # `builder` for a workload of `kind`, and return them, each null when
      # unset. Only a Deployment or a StatefulSet takes `replicasPerDomain`,
      # and only a Deployment takes `surge`, because a StatefulSet stops a
      # pod before it starts its replacement.
      placementArgsOf =
        builder: kind: attrs:
        let
          subject = "${kind} '${attrs.name or attrs.metadata.name or "?"}'";
          workloadObject = {
            inherit kind;
            name = builtins.unsafeDiscardStringContext (attrs.name or attrs.metadata.name or "?");
          };
          takenBy = {
            replicasPerDomain = [
              "Deployment"
              "StatefulSet"
            ];
            surge = [ "Deployment" ];
          };
          argument =
            name: check:
            if !(attrs ? ${name}) then
              null
            else if !(builtins.elem kind takenBy.${name}) then
              fail {
                object = workloadObject;
                message = "${builder} for ${subject} sets `${name}`, which is supported only on ${
                  lib.concatStringsSep " and " takenBy.${name}
                } workloads.";
                fix = "Remove `${name}` from the ${builder} call for ${subject}.";
              }
            else
              check {
                value = attrs.${name};
                what = "the `${name}` argument of ${builder} for ${subject}";
                object = workloadObject;
                inherit fail;
              };
        in
        {
          replicasPerDomain = argument "replicasPerDomain" availabilityLib.checkReplicasPerDomain;
          surge = argument "surge" availabilityLib.checkSurge;
        };

      # The builder arguments that `placementArgsOf` reads, which never reach
      # the manifest.
      placementArgNames = [
        "replicasPerDomain"
        "surge"
      ];

      # Force pod validation through outPath so rawSelector remains available
      # without sealing the workload. Validation can traverse ConfigMap and
      # Service references that lead back to rawSelector. Every emitted
      # resource forces outPath, so each check still runs. A check that
      # returns a list returns warnings, which join the resource's `_warnings`.
      withChecks =
        checks: res:
        res
        // {
          outPath = builtins.foldl' (acc: c: builtins.seq c acc) res.outPath checks;
          _warnings =
            (res._warnings or [ ])
            ++ ownWarnings (builtins.concatMap (c: if builtins.isList c then c else [ ]) checks);
        };

      # Check and seal pod workload `workload`, a manifest-shaped set of
      # `kind`, and return it sealed through `sealWorkload`. Every pod builder
      # ends here: a typed builder after `shapeWorkload`, and
      # `mkHelmWorkload` with the object the chart rendered. The checks read
      # the workload as it will be sealed, at the pod template path
      # `core/workload-kinds.nix` gives for the kind.
      #
      # Every kind runs the same checks. `checkSelectorSubset` runs when the
      # workload has `spec.selector.matchLabels`, so a CronJob, and a Job
      # that lets Kubernetes generate its selector, skip it. `checkDaemonSet`
      # and `checkSpreadFeasible` find nothing to refuse on a kind that is not
      # a DaemonSet or has no `spec.replicas`. `checks` holds the checks only
      # one kind of caller runs, such as those on a builder's own arguments.
      #
      # `selector` is the labels that claim the workload's pods, for edge
      # analysis and the interceptors. It is read lazily, so a workload whose
      # selector no reader needs builds without one.
      checkAndSealWorkload =
        {
          kind,
          builder,
          workload,
          selector,
          checks,
          # The error id a named-port refusal carries, as `{ id = ...; }`, or
          # `{ }`.
          namedPortsId,
          workloadCeiling,
          workloadCeilingReason,
          placementArgs,
          cloudIdentityEgress,
          fromChart,
          networkDeps,
        }:
        let
          name = workload.name or workload.metadata.name or "?";
          spec = workload.spec or { };
          template = podSpecLib.podTemplateOf workload;
          templateSpec = template.spec or { };
        in
        withChecks
          (
            checks
            ++ [
              (builtins.deepSeq placementArgs null)
              (validators.checkDaemonSet kind)
              (validators.checkSpreadFeasible {
                inherit kind name templateSpec;
                replicas = spec.replicas or null;
              })
              (validators.checkPrivileged templateSpec)
              (validators.checkCriticalPriority templateSpec)
            ]
            ++ lib.optional (spec ? selector.matchLabels) (
              validators.checkSelectorSubset spec.selector.matchLabels (template.metadata.labels or { }) kind
            )
            ++ [
              (validators.checkNamedPorts namedPortsId templateSpec)
              (validators.checkContainerResources templateSpec)
              (validators.checkFieldRefs templateSpec)
            ]
          )
          (sealWorkload {
            inherit
              selector
              workloadCeiling
              workloadCeilingReason
              placementArgs
              cloudIdentityEgress
              builder
              fromChart
              networkDeps
              ;
            workloadInput = workload;
            workloadKind = kind;
            hostNetwork = templateSpec.hostNetwork or false;
          });

      # Build a pod workload of `kind` from the arguments `attrs` of typed
      # builder `builder`, and check and seal it. `core/workload-kinds.nix`
      # gives each kind's differences: where its pod template sits, whether
      # `spec.selector` claims its pods, whether it serves, and whether it
      # reruns.
      #
      # Shaping turns `serviceAccount` into `serviceAccountName`, adds the
      # selector labels and the cloud identity to the template, writes
      # `spec.selector`, and labels the workload. A serving kind also gets
      # `app.kubernetes.io/name`, and a Job gets the rerun rule. A builder
      # call adds three checks a chart object does not run:
      # `refuseOwnArguments` and the `availability` ceiling read the call's
      # arguments, and `checkNamespacedRefs` needs the string context of the
      # names, which chart templates do not have.
      shapeWorkload =
        {
          kind,
          apiVersion,
          builder,
        }:
        attrs:
        let
          kindInfo = workloadKinds.kinds.${kind};
          name = attrs.name or "?";
          hasSelector = kindInfo.selector or false;
          serves = kindInfo.serves or false;
          templatePath = workloadKinds.templatePathOf kind;
          templatePathText = lib.concatStringsSep "." templatePath;
          rawSpec =
            if kind == "StatefulSet" then _expandHeadlessService (attrs.spec or { }) else attrs.spec or { };
          template = podSpecLib.podTemplateOf {
            inherit kind;
            spec = rawSpec;
          };
          templateMeta = template.metadata or { };
          rawTemplateSpec = checkServiceAccountField "${kind} `${name}`" (template.spec or { });
          templateSpec = _expandServiceAccount rawTemplateSpec;

          # The selector the instance's `selectors` option sets for this
          # workload, or null.
          instanceSelector =
            if kindInfo.selectorRequired or false then
              workloadSelectors.${availabilityLib.objectKey kind name} or null
            else
              null;

          # The labels that claim the workload's pods: the instance's own
          # selector for it, or the package's.
          selector = if instanceSelector != null then instanceSelector else packageSelector;

          # The package's selector: `spec.selector` when the kind has one,
          # and otherwise the template labels. A CronJob without template
          # labels gets the scope's selector labels.
          packageSelector =
            if hasSelector && rawSpec ? selector.matchLabels then
              rawSpec.selector.matchLabels
            else if kindInfo.selectorRequired or false then
              fail {
                message = "${kind} '${name}' (built with ${builder}) is missing spec.selector.matchLabels, which Kubernetes requires.";
                fix = "Set `spec.selector.matchLabels = scope.selectorLabels;` in the ${builder} call.";
              }
            else if templateMeta ? labels then
              templateMeta.labels
            else if !hasSelector then
              selectorLabels
            else
              fail {
                message = "${kind} '${name}' (built with ${builder}) sets neither spec.selector.matchLabels nor ${templatePathText}.metadata.labels, so Kix cannot identify its pods.";
                fix = "Set `${templatePathText}.metadata.labels` (for example, to `scope.selectorLabels`).";
              };

          identity = cloudIdentityLib.forPod {
            inherit fail kind rawTemplateSpec;
            subject = "${kind} `${name}`";
          };

          # Workload labels: `app.kubernetes.io/name` on a serving kind, then
          # the selector labels, then the author's. The name label is there
          # for the `governance.labelStandards` rule, which checks serving
          # kinds only. Jobs and CronJobs go without it, so they build as they
          # did before the label was added. A selector that follows
          # upstream (`app`, `name`) lacks `app.kubernetes.io/name`, so it
          # defaults to the instance name. The template gets the workload's
          # `app.kubernetes.io/name`, the selector labels, and then the labels
          # the author sets on the template, so a template that sets one label
          # of its own still matches the selector. `checkSelectorSubset`
          # refuses an author label that gives a selector key another value.
          # With a selector from the instance, the package's selector labels
          # stay on the workload and its pods, because other objects of the
          # package may select on them, and the instance's labels win.
          appName = lib.optionalAttrs serves { "app.kubernetes.io/name" = instanceName; };
          fromInstance = lib.optionalAttrs (instanceSelector != null) instanceSelector;
          workloadLabels = appName // packageSelector // (attrs.labels or { }) // fromInstance;
          templateLabels =
            lib.optionalAttrs serves {
              "app.kubernetes.io/name" = workloadLabels."app.kubernetes.io/name";
            }
            // packageSelector
            // (templateMeta.labels or { })
            // fromInstance;

          # Return `obj` with `value` at `path`.
          setAt =
            path: value: obj:
            if path == [ ] then
              value
            else
              obj
              // {
                ${builtins.head path} = setAt (builtins.tail path) value (obj.${builtins.head path} or { });
              };

          # `spec.selector` keeps only `matchLabels`. A Job's is optional, so
          # it is written only when the author set one.
          specWithSelector =
            if hasSelector && ((kindInfo.selectorRequired or false) || rawSpec ? selector) then
              removeAttrs rawSpec [ "selector" ] // { selector.matchLabels = selector; }
            else
              rawSpec;
          shapedSpec = setAt (builtins.tail templatePath) {
            metadata = identity.metadata (templateMeta // { labels = templateLabels; });
            spec = templateSpec;
          } specWithSelector;

          # A Job's pod template is immutable, so a changed Job that kept its
          # name could never be applied. A typed Job therefore carries the
          # rerun rule, and the deploy recreates it when its content changes.
          # A value the package sets wins, so the cross-resource check still
          # refuses one it does not support.
          rerunAnnotations = lib.optionalAttrs (kindInfo.rerun or false) {
            ${kixKeys.rerun} = kixAnnotations.values.rerunOnChange;
          };

          workloadCeiling = workloadCeilingOf kind attrs;
          placementArgs = placementArgsOf builder kind attrs;
        in
        checkAndSealWorkload {
          inherit
            kind
            builder
            selector
            workloadCeiling
            placementArgs
            ;
          workload =
            removeAttrs attrs (
              [
                "spec"
                "availability"
              ]
              ++ placementArgNames
            )
            // {
              inherit apiVersion kind;
              spec = shapedSpec;
              labels = workloadLabels;
            }
            // lib.optionalAttrs (rerunAnnotations != { } || identity.annotations != { }) {
              annotations = rerunAnnotations // (attrs.annotations or { }) // identity.annotations;
            };
          checks = [
            (refuseOwnArguments builder (workloadKindFixes builder) attrs)
            workloadCeiling
            (validators.checkNamespacedRefs templateSpec)
            (validators.checkDuplicateNames templateSpec)
          ];
          # A probe in a Job or a CronJob that names an undeclared port
          # refuses with K1147, the change record that explains the refusal.
          namedPortsId = lib.optionalAttrs (!serves) { id = "K1147"; };
          workloadCeilingReason = attrs.availability.reason or null;
          cloudIdentityEgress = identity.egress;
          fromChart = false;
          networkDeps = [ ];
        };

      mkWorkload =
        apiVersion: kind:
        shapeWorkload {
          inherit apiVersion kind;
          builder = builderFor.${kind};
        };

      mkJob = shapeWorkload {
        apiVersion = "batch/v1";
        kind = "Job";
        builder = builderFor.Job;
      };

      mkCronJob = shapeWorkload {
        apiVersion = "batch/v1";
        kind = "CronJob";
        builder = builderFor.CronJob;
      };

      # Check and seal a workload a Helm chart rendered, as the chart wrote
      # it. It checks duplicate names with `checkDuplicateNamesChart`, which
      # allows a repeated env name, because charts often append overrides
      # and the API server keeps the last.
      mkHelmWorkload =
        attrs:
        let
          kind =
            attrs.kind or (fail {
              message = "mkHelmWorkload: kind is required.";
            });
          hasSelector = workloadKinds.kinds.${kind}.selector or false;
          spec = attrs.spec or { };
          template = podSpecLib.podTemplateOf {
            inherit kind spec;
          };
          templatePathText = lib.concatStringsSep "." (workloadKinds.templatePathOf kind);
        in
        checkAndSealWorkload {
          inherit kind;
          builder = "scope.mkHelmWorkload";
          # `networkDeps` goes to edge analysis only, so its store context
          # does not enter the manifest.
          workload = removeAttrs attrs ([ "networkDeps" ] ++ placementArgNames) // {
            inherit kind;
            apiVersion = attrs.apiVersion or "apps/v1";
          };
          selector =
            if hasSelector && spec ? selector.matchLabels then
              spec.selector.matchLabels
            else
              template.metadata.labels or (fail {
                message =
                  "${kind} '${attrs.name or attrs.metadata.name or "?"}' (built with scope.mkHelmWorkload) sets "
                  + (if hasSelector then "neither spec.selector.matchLabels nor " else "no ")
                  + "${templatePathText}.metadata.labels, so Kix cannot select its pods.";
                fix =
                  "Set `${templatePathText}.metadata.labels`"
                  + lib.optionalString hasSelector " (or `spec.selector.matchLabels`)"
                  + " in the chart values or with `patchResources` on `importChart`.";
              });
          checks = [ (validators.checkDuplicateNamesChart (template.spec or { })) ];
          namedPortsId = { };
          workloadCeiling = null;
          workloadCeilingReason = null;
          placementArgs = placementArgsOf "scope.mkHelmWorkload" kind attrs;
          cloudIdentityEgress = [ ];
          fromChart = true;
          networkDeps = attrs.networkDeps or [ ];
        };

      mkOptional =
        cond: builder:
        if cond then (if builtins.isFunction builder then builder null else builder) else null;

      mkWebhookService =
        {
          name,
          selector,
          port ? 443,
          targetPort ? "webhook",
          caBundle ? null,
          validating ? [ ],
          mutating ? [ ],
          extraServiceSpec ? { },
        }:
        let
          svc = scopeMkResource {
            apiVersion = "v1";
            kind = "Service";
            inherit name;
            spec = {
              inherit selector;
              ports = [
                {
                  name = "webhook";
                  inherit port targetPort;
                  protocol = "TCP";
                }
              ];
            }
            // extraServiceSpec;
          };

          clientConfigFor =
            hook:
            {
              service = {
                name = svc.out.name;
                namespace = namespaceName;
                path = hook.path;
                inherit port;
              };
            }
            // lib.optionalAttrs (caBundle != null) { inherit caBundle; };

          buildHook = hook: {
            name = hook.name;
            admissionReviewVersions = hook.admissionReviewVersions or [ "v1" ];
            sideEffects = hook.sideEffects or "None";
            failurePolicy = hook.failurePolicy or "Fail";
            matchPolicy = hook.matchPolicy or "Equivalent";
            timeoutSeconds = hook.timeoutSeconds or 10;
            rules = map (rule: {
              apiGroups = rule.apiGroups or [ "*" ];
              apiVersions = rule.apiVersions or [ "*" ];
              operations =
                rule.operations or [
                  "CREATE"
                  "UPDATE"
                ];
              resources = rule.resources;
              scope = rule.scope or "*";
            }) (hook.rules or [ ]);
            clientConfig = clientConfigFor hook;
          };

          validatingRes =
            if validating == [ ] then
              null
            else
              scopeMkClusterResource {
                apiVersion = "admissionregistration.k8s.io/v1";
                kind = "ValidatingWebhookConfiguration";
                name = "${name}-validating";
                extra.webhooks = map buildHook validating;
              };

          mutatingRes =
            if mutating == [ ] then
              null
            else
              scopeMkClusterResource {
                apiVersion = "admissionregistration.k8s.io/v1";
                kind = "MutatingWebhookConfiguration";
                name = "${name}-mutating";
                extra.webhooks = map buildHook mutating;
              };
        in
        {
          service = svc;
        }
        // lib.optionalAttrs (validatingRes != null) { validatingConfiguration = validatingRes; }
        // lib.optionalAttrs (mutatingRes != null) { mutatingConfiguration = mutatingRes; };

      mkCRD =
        attrs:
        let
          crdSpec =
            attrs.spec or (fail {
              message = "mkCRD: spec is required.";
            });
          labels = attrs.labels or { };
          annotations = attrs.annotations or { };
          crKind = crdSpec.names.kind;
          group = crdSpec.group;
          plural = crdSpec.names.plural;
          inherit (k8s.crdVersionsOf crdSpec) version servedVersions crdScope;
          declaration = k8s.declareKind {
            inherit fail group;
            kind = crKind;
            site = "scope.mkCRD";
            declaredBy = "scope.mkCRD ${plural}.${group} in ${namespaceName}/${instanceName}";
            accepted = k8s.mkCRDArguments;
          } attrs;

          crdResource = builtins.seq declaration (scopeMkClusterResource {
            apiVersion = "apiextensions.k8s.io/v1";
            kind = "CustomResourceDefinition";
            name = "${plural}.${group}";
            inherit labels;
            ownership = attrs.ownership or { };
            extra = {
              spec = crdSpec;
            }
            // lib.optionalAttrs (annotations != { }) {
              metadata = { inherit annotations; };
            };
          });

          crdBuilders = k8s.mkCRDBuilders {
            crdOrRef = crdResource;
            inherit
              declaration
              version
              servedVersions
              crdScope
              ;
          };
        in
        crdResource
        // {
          out = crdResource.out // crdBuilders;
        };

      mkImportMarker = k8s.mkImportMarker {
        mkResource = scopeMkResource;
        inherit namespaceName;
      };

      mkCRDRef = k8s.mkCRDRefHandle {
        mkResource = scopeMkResource;
        inherit instanceName namespaceName fail;
      };

      mkCR = crd: args: crd.out.mkCR scopeObj args;

      mkSecret =
        {
          name,
          keys ? null,
          type ? "Opaque",
          stringData ? { },
          source ? null,
          # Keys whose value is in the manifest and is not a credential (a
          # username, a host). The security.secretSourceAccepted rule accepts them
          # whatever `cluster.secrets.accept` lists.
          plainKeys ? [ ],
          meta ? { },
          labels ? { },
          annotations ? { },
          requires ? [ ],
          extra ? { },
        }:
        let
          valuedKeys = builtins.attrNames (stringData // (extra.data or { }) // (extra.stringData or { }));

          # Keys that are public by definition of the Secret type.
          typePlainKeys =
            {
              "kubernetes.io/basic-auth" = [ "username" ];
              "kubernetes.io/tls" = [
                "tls.crt"
                "ca.crt"
              ];
            }
            .${type} or [ ];

          unknownPlain = builtins.filter (k: !(builtins.elem k valuedKeys)) plainKeys;
          _plainCheck =
            if unknownPlain == [ ] then
              null
            else
              fail {
                message = "mkSecret \"${name}\": plainKeys lists ${builtins.concatStringsSep ", " unknownPlain}, which has no value in stringData or extra.data. plainKeys marks a key whose value is written in the manifest and is not a credential.";
              };

          declaredKeys =
            if keys != null then
              keys
            else if valuedKeys != [ ] then
              valuedKeys
            else
              fail {
                message = "mkSecret \"${name}\": either 'keys' or 'stringData' must be provided.";
              };

          # Every key with a value must be declared, or the stamp and the
          # security.secretSourceAccepted rule would miss it.
          undeclared = builtins.filter (k: !(builtins.elem k declaredKeys)) valuedKeys;
          _declaredCheck =
            if undeclared == [ ] then
              null
            else
              fail {
                message = "mkSecret \"${name}\": key(s) ${builtins.concatStringsSep ", " undeclared} have a value in stringData or extra.data but are not in 'keys'.";
                fix = "List every key the Secret holds, or omit 'keys' to derive them from the values.";
              };

          # Without a SOPS source nothing fills a key at deploy, so a key with
          # no value here would be missing from the live Secret. Kubernetes
          # fills a service-account-token Secret itself.
          unvalued = builtins.filter (k: !(builtins.elem k valuedKeys)) declaredKeys;
          effectiveKeys =
            if source != null || type == "kubernetes.io/service-account-token" || unvalued == [ ] then
              declaredKeys
            else
              fail {
                message = "mkSecret \"${name}\": key(s) ${builtins.concatStringsSep ", " unvalued} have no value and there is no SOPS source, so the Secret would be created without them and a pod that reads them would not start.";
                fix = "Give the values in stringData, set source to a SOPS file that holds them, or use scope.mkSecretRef when something outside Kix creates this Secret.";
              };

          # Return the value source for a declared key. Keys without an inline
          # value are populated by SOPS at deploy time, or by Kubernetes for
          # service-account tokens.
          sourceOf =
            k:
            if builtins.elem k valuedKeys then
              (if builtins.elem k plainKeys || builtins.elem k typePlainKeys then "plain" else "inline")
            else if source != null then
              "sops"
            else
              "controller";
          secretSources =
            if effectiveKeys == [ ] then
              "*=controller"
            else
              builtins.concatStringsSep "," (map (k: "${k}=${sourceOf k}") effectiveKeys);
          _sourceChecks = builtins.seq _plainCheck _declaredCheck;

          # A digest of the encrypted file, so the deploy can check that the
          # file it decrypts is the one this build read.
          digest = if source == null then null else builtins.hashFile "sha256" source;

          realizedSource =
            if source == null then
              null
            else
              builtins.path {
                path = source;
                # `builtins.path` requires a store path name without string context.
                name = baseNameOf (builtins.unsafeDiscardStringContext (toString source));
              };

          resource = scopeMkResource {
            apiVersion = "v1";
            kind = "Secret";
            inherit
              name
              labels
              requires
              ;
            annotations =
              annotations
              // {
                ${kixKeys.secretKeys} = builtins.concatStringsSep "," effectiveKeys;
                ${kixKeys.secretSources} = builtins.seq _sourceChecks secretSources;
              }
              // lib.optionalAttrs (source != null) {
                ${kixKeys.sopsSource} = toString realizedSource;
                ${kixKeys.sopsDigest} = digest;
              }
              // lib.optionalAttrs (meta ? classification) {
                ${kixKeys.classification} = meta.classification;
              }
              // lib.optionalAttrs (meta ? rotationPolicy) {
                ${kixKeys.rotationPolicy} = meta.rotationPolicy;
              };
            extra = {
              inherit type;
            }
            // lib.optionalAttrs (stringData != { }) { inherit stringData; }
            // extra;
          };

          resourceCtx = builtins.getContext "${resource}";
          attachCtx = value: builtins.appendContext (toString value) resourceCtx;

          secretHelpers = k8s.mkSecretHelpers {
            inherit name type attachCtx;
            keys = effectiveKeys;
            namespace = namespaceName;
          };
        in
        resource
        // {
          out =
            resource.out
            // secretHelpers
            # A package that needs the value in a second namespace renders
            # another Secret from the same file (kix.contracts.secret).
            // lib.optionalAttrs (source != null) {
              sops = { inherit source digest; };
            };
        };

      # Reference a Secret created outside Kix. `keys` lists the keys that pods
      # read by name, and deployment waits until the live Secret contains each of
      # them. Use `keys = [ ]` only when pods mount or import the whole Secret
      # without referencing individual keys.
      mkSecretRef =
        {
          name,
          keys,
          type ? "Opaque",
          requires ? [ ],
          reflect ? false,
        }:
        let
          _ =
            if !(builtins.isList keys) then
              fail {
                message = "mkSecretRef \"${name}\": 'keys' must be a list of strings (got ${builtins.typeOf keys}).";
              }
            else
              null;

          markerName = "secret-ref-${instanceName}-${name}";

          marker = builtins.seq _ (mkImportMarker {
            inherit markerName;
            importKind = "Secret";
            importApiVersion = "v1";
            importName = name;
            extraAnnotations = {
              ${kixKeys.secretType} = type;
            }
            // lib.optionalAttrs (keys != [ ]) {
              ${kixKeys.importSecretKeys} = builtins.concatStringsSep "," keys;
            };
            extraRequires = requires;
          });

          resourceCtx = builtins.getContext "${marker}";
          attachCtx = value: builtins.appendContext (toString value) resourceCtx;

          secretHelpers = k8s.mkSecretHelpers {
            inherit
              name
              keys
              type
              attachCtx
              ;
            namespace = namespaceName;
            reflected = reflect;
          };
        in
        marker
        // {
          # The out has no contentHash, because something outside Kix writes
          # the data. Packages read a missing contentHash as the sign to
          # restart pods through reloader instead of a checksum annotation.
          out = {
            name = attachCtx name;
          }
          // secretHelpers;
        };

      mkServiceRef =
        {
          name,
          selector,
          ports,
          # `metadata.labels` on the external Service, such as an operator's
          # `operated-prometheus = "true"`. ServiceMonitors select Services by
          # these labels, so monitors targeting this ref use `out.labels` and
          # `monitorSelectorMatchesService` reads them from the marker.
          labels ? { },
          requires ? [ ],
        }:
        let
          markerName = "service-ref-${instanceName}-${name}";

          marker = mkImportMarker {
            inherit markerName;
            importKind = "Service";
            importApiVersion = "v1";
            importName = name;
            extraAnnotations = {
              ${kixKeys.serviceSelector} = builtins.toJSON selector;
              ${kixKeys.servicePorts} = builtins.toJSON ports;
            }
            // lib.optionalAttrs (labels != { }) {
              ${kixKeys.serviceLabels} = builtins.toJSON labels;
            };
            extraRequires = requires;
          };

          resourceCtx = builtins.getContext "${marker}";
          attachCtx = value: builtins.appendContext (toString value) resourceCtx;

          # Mint an endpoint fact from the declared selector and ports so network
          # policy analysis treats the ref like a managed Service.
          endpointFactCtx = k8s.facts.mkFact "endpoint" {
            inherit name selector ports;
            namespace = namespaceName;
          };
          attachConnectCtx = value: builtins.appendContext (toString value) (resourceCtx // endpointFactCtx);

          fqdn = "${name}.${namespaceName}.svc.${clusterDomain}";
        in
        marker
        // {
          factTokens = {
            endpoint = endpointFactCtx;
          };
          out = {
            name = attachCtx name;
            fqdn = attachConnectCtx fqdn;
            port = attachConnectCtx (toString (builtins.head ports).port);
            ports = ports;
            inherit selector;
            # Attach the marker's string context so monitors built from
            # `out.labels` depend on the ref.
            labels = lib.mapAttrs (_: v: attachCtx v) labels;
          };
        };
    };
}
