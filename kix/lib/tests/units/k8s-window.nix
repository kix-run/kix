# Tests for the Kubernetes window of a Kix release (core/kubernetes.nix)
# and for the two ranges of `meta.k8s`.

{
  lib,
  eval,
  mkCluster,
  evalFails,
  evalCaught,
  ...
}:

let
  inherit (import ../../core/kubernetes.nix) window minimum;

  failedOn =
    k8sVersion:
    (evalCaught.buildCluster {
      name = "test";
      modules = [ { inherit k8sVersion; } ];
    }).diagnostics.failedAssertions;
  versions = import ../../core/version.nix { inherit lib; };
  metaLib = import ../../meta.nix { inherit lib; };

  stableDir = ../../../packages/stable;
  stableNames = builtins.attrNames (
    lib.filterAttrs (_: type: type == "directory") (builtins.readDir stableDir)
  );

  # Read a package's `meta` without evaluating its build. `path` is
  # relative to kix/packages, such as "stable/valkey".
  metaAt =
    path:
    let
      name = baseNameOf path;
    in
    (eval.callPackagePhase1 {
      package = import (../../../packages + "/${path}");
      scope = {
        instanceName = name;
        namespaceName = name;
      };
    }).meta;
  metaOf = name: metaAt "stable/${name}";

  # What each package's ranges do at chosen Kubernetes versions. `refuses`
  # names versions outside the hard range and `id` the change record the
  # refusal prints. `warns` names versions the package accepts outside
  # upstream's stated support, and `accepts` versions inside both.
  ranges = {
    "stable/kube-state-metrics" = {
      refuses = [ "1.24" ];
      noReason = true;
      warns = [
        "1.35"
        "1.36.4"
      ];
      accepts = [ "1.37.0" ];
    };
    "stable/victoria-metrics-operator" = {
      refuses = [ "1.24" ];
      noReason = true;
      accepts = [
        "1.25"
        "1.37"
      ];
    };
    "stable/cnpg-operator" = {
      refuses = [ "1.30" ];
      noReason = true;
      warns = [
        "1.31"
        "1.34"
      ];
      accepts = [
        "1.35"
        "1.37"
      ];
    };
    "experimental/cert-manager" = {
      warns = [
        "1.33"
        "1.39"
      ];
      accepts = [
        "1.34"
        "1.38"
      ];
    };
    "experimental/cilium" = {
      warns = [
        "1.32"
        "1.37"
      ];
      accepts = [
        "1.33"
        "1.36"
      ];
    };
    "experimental/datadog-agent" = {
      warns = [
        "1.18"
        "1.38"
      ];
      accepts = [
        "1.19"
        "1.37"
      ];
    };
    "experimental/datadog-operator" = {
      warns = [
        "1.18"
        "1.37"
      ];
      accepts = [
        "1.19"
        "1.36"
      ];
    };
    "experimental/db-operator" = {
      warns = [
        "1.33"
        "1.37"
      ];
      accepts = [
        "1.34"
        "1.36"
      ];
    };
    "experimental/descheduler" = {
      warns = [
        "1.34"
        "1.38"
      ];
      accepts = [
        "1.35"
        "1.37"
      ];
    };
    "experimental/envoy-gateway-controller" = {
      refuses = [ "1.33" ];
      noReason = true;
      warns = [ "1.38" ];
      accepts = [
        "1.34"
        "1.37"
      ];
    };
    "experimental/external-secrets" = {
      warns = [
        "1.36"
        "1.38"
      ];
      accepts = [ "1.37" ];
    };
    "experimental/flux" = {
      warns = [
        "1.34"
        "1.35.1"
      ];
      accepts = [
        "1.35.2"
        "1.38"
      ];
    };
    "experimental/gateway-api" = {
      refuses = [ "1.31" ];
      warns = [
        "1.32"
        "1.38"
      ];
      accepts = [
        "1.33"
        "1.37"
      ];
    };
    "experimental/infisical-operator" = {
      warns = [
        "1.28"
        "1.34"
      ];
      accepts = [
        "1.29"
        "1.33"
      ];
    };
    "experimental/metrics-server" = {
      warns = [
        "1.30"
        "1.33"
      ];
      accepts = [
        "1.34"
        "1.37"
      ];
    };
    "experimental/openbao" = {
      warns = [
        "1.35"
        "1.39"
      ];
      accepts = [
        "1.36"
        "1.38"
      ];
    };
    "experimental/rocketchat" = {
      warns = [
        "1.34"
        "1.39"
      ];
      accepts = [
        "1.35"
        "1.38"
      ];
    };
    "experimental/stackgres-operator" = {
      refuses = [ "1.24" ];
      noReason = true;
      warns = [ "1.39" ];
      accepts = [
        "1.25"
        "1.38"
      ];
    };
    "experimental/tailscale" = {
      refuses = [ "1.24" ];
      accepts = [
        "1.25"
        "1.40"
      ];
    };
    "experimental/traefik" = {
      warns = [
        "1.35"
        "1.39"
      ];
      accepts = [
        "1.36"
        "1.38"
      ];
    };
    "experimental/cdi" = {
      warns = [
        "1.35"
        "1.38"
      ];
      accepts = [
        "1.36"
        "1.37"
      ];
    };
    "experimental/karpenter" = {
      warns = [
        "1.31"
        "1.38"
      ];
      accepts = [
        "1.32"
        "1.37"
      ];
    };
    "experimental/kubevirt" = {
      warns = [
        "1.34"
        "1.38"
      ];
      accepts = [
        "1.35"
        "1.37"
      ];
    };
    "experimental/vcluster" = {
      warns = [
        "1.33"
        "1.37"
      ];
      accepts = [
        "1.34"
        "1.36"
      ];
    };
    "experimental/spegel" = {
      refuses = [ "1.33" ];
      id = "K8826";
      warns = [
        "1.34"
        "1.38"
      ];
      accepts = [
        "1.35"
        "1.37"
      ];
    };
    "experimental/snapshot-controller" = {
      refuses = [ "1.24" ];
      accepts = [
        "1.25"
        "1.40"
      ];
    };
    "experimental/keycloak" = {
      warns = [
        "1.30"
        "1.35.0"
      ];
      accepts = [
        "1.31.2"
        "1.34.0"
      ];
    };
    "experimental/nats" = {
      warns = [
        "1.34"
        "1.37"
      ];
      accepts = [
        "1.35"
        "1.36"
      ];
    };
    "experimental/mariadb-operator" = {
      warns = [ "1.30" ];
      accepts = [
        "1.31"
        "1.37"
      ];
    };
    "experimental/n8n" = {
      refuses = [ "1.24" ];
      id = "K1269";
      accepts = [
        "1.25"
        "1.40"
      ];
    };
    "experimental/prometheus-operator" = {
      refuses = [ "1.28" ];
      id = "K5992";
      accepts = [
        "1.29"
        "1.40"
      ];
    };
    "experimental/percona-mongodb-operator" = {
      warns = [
        "1.33"
        "1.38"
      ];
      accepts = [
        "1.34"
        "1.37"
      ];
    };
    "experimental/reloader" = {
      refuses = [ "1.18" ];
      id = "K8986";
      accepts = [
        "1.19"
        "1.37"
      ];
    };
    "experimental/strimzi-kafka-operator" = {
      warns = [
        "1.31"
        "1.36"
      ];
      accepts = [
        "1.32"
        "1.35"
      ];
    };
    "experimental/velero" = {
      warns = [ "1.17" ];
      accepts = [
        "1.18"
        "1.37"
      ];
    };
    "experimental/clickhouse-operator" = {
      refuses = [ "1.24" ];
      accepts = [
        "1.25"
        "1.40"
      ];
    };
    "experimental/clickhouse-logs" = {
      refuses = [ "1.31" ];
      id = "K3359";
      accepts = [
        "1.32"
        "1.37"
      ];
    };
    "experimental/tempo" = {
      refuses = [ "1.24" ];
      id = "K2763";
      accepts = [
        "1.25"
        "1.37"
      ];
    };
    "experimental/loki-logs" = {
      refuses = [ "1.31" ];
      id = "K3359";
      accepts = [
        "1.32"
        "1.37"
      ];
    };
    "stable/harbor" = {
      refuses = [ "1.19" ];
      id = "K5312";
      accepts = [
        "1.20"
        "1.38"
      ];
    };
    "experimental/external-dns" = {
      refuses = [ "1.20" ];
      id = "K3140";
      accepts = [
        "1.21"
        "1.40"
      ];
    };
    "experimental/rabbitmq-operator" = {
      refuses = [ "1.30" ];
      id = "K5618";
      accepts = [
        "1.31"
        "1.37"
      ];
    };
    "experimental/volsync" = {
      refuses = [ "1.26" ];
      accepts = [
        "1.27"
        "1.38"
      ];
    };
    "experimental/zfs-localpv" = {
      refuses = [ "1.22" ];
      accepts = [
        "1.23"
        "1.37.0"
      ];
    };
    "experimental/loki" = {
      refuses = [ "1.24" ];
      id = "K0459";
      accepts = [
        "1.25"
        "1.37"
      ];
    };
    "experimental/cnpg-barman-cloud" = {
      refuses = [ "1.30" ];
      accepts = [
        "1.31"
        "1.40"
      ];
    };
  };

  rangeProblems =
    path: want:
    let
      result =
        k8sVersion:
        metaLib.checkMetaStatic {
          packageMeta = metaAt path;
          instanceName = baseNameOf path;
          namespaceName = "apps";
          clusterConfig = { inherit k8sVersion; };
          resolvedDepMeta = { };
          resolutionIndex.byKey = { };
        };
      refusalsAt = v: map (a: a.message) (builtins.filter (a: !a.assertion) (result v).assertions);
      warningsAt = v: map (w: w.message) (result v).warnings;
      k8s = (metaAt path).k8s;
      reason = k8s.reason or "";
      source = k8s.supported.source or "";
      # Return whether one of `messages` holds `text`, which must not be empty.
      states = text: messages: text != "" && builtins.any (lib.hasInfix text) messages;
      problem = v: what: {
        ${if v == null then "unset" else v} =
          "${what}: refusals ${builtins.toJSON (refusalsAt v)}, warnings ${builtins.toJSON (warningsAt v)}";
      };
    in
    lib.mergeAttrsList (
      map (
        v:
        lib.optionalAttrs (
          refusalsAt v == [ ]
          || (!(want.noReason or false) && !(states reason (refusalsAt v)))
          || (want ? id && !(builtins.any (lib.hasInfix "[${want.id}]") (refusalsAt v)))
        ) (problem v "expected a refusal that gives the package's reason")
      ) (want.refuses or [ ])
      ++ map (
        v:
        lib.optionalAttrs (
          refusalsAt v != [ ] || builtins.length (warningsAt v) != 1 || !(states source (warningsAt v))
        ) (problem v "expected one warning that gives the package's source")
      ) (want.warns or [ ])
      ++ map (
        v: lib.optionalAttrs (refusalsAt v != [ ] || warningsAt v != [ ]) (problem v "expected neither")
      ) ((want.accepts or [ ]) ++ [ null ])
    );

  # Name the window versions that the hard range of `name` refuses.
  refusedInWindow =
    name:
    let
      k8s = (metaOf name).k8s or { };
    in
    builtins.filter
      (
        v:
        (k8s ? minVersion && versions.atLeast v k8s.minVersion == false)
        || (k8s ? maxVersion && versions.atMost v k8s.maxVersion == false)
      )
      (
        lib.unique [
          window.minVersion
          window.maxVersion
        ]
      );

  uncovered = lib.filterAttrs (_: refused: refused != [ ]) (lib.genAttrs stableNames refusedInWindow);

  check =
    k8s: k8sVersion:
    metaLib.checkMetaStatic {
      packageMeta = { inherit k8s; };
      instanceName = "app";
      namespaceName = "apps";
      clusterConfig = { inherit k8sVersion; };
      resolvedDepMeta = { };
      resolutionIndex.byKey = { };
    };
  refusals = k8s: v: builtins.filter (a: !a.assertion) (check k8s v).assertions;
  warnings = k8s: v: map (w: w.message) (check k8s v).warnings;

  both = {
    minVersion = "1.30";
    reason = "[K0000] the operand reads an API served from 1.30";
    supported = {
      minVersion = "1.35";
      maxVersion = "1.36";
      source = "the upstream support table";
    };
  };
in
lib.mapAttrs' (
  path: want:
  lib.nameValuePair "k8s-range-${baseNameOf path}" (
    rangeProblems path want == { }
    || throw "k8s-range-${baseNameOf path}: ${builtins.toJSON (rangeProblems path want)}"
  )
) ranges
// {
  # A cluster older than the oldest Kubernetes Kix runs against fails the
  # build with the id the CLI prints when it meets such a server.
  k8s-minimum-refuses-older-clusters =
    let
      refused = v: builtins.any (lib.hasInfix "K7858") (map builtins.toJSON (failedOn v));
    in
    (
      minimum == "1.30"
      && refused "1.29"
      && refused "1.29.4"
      && !(refused minimum)
      && !(refused "1.36")
      && !(refused "1")
      && !(refused null)
      && builtins.any (lib.hasInfix "requires Kubernetes 1.30 or newer") (
        map builtins.toJSON (failedOn "1.29")
      )
    )
    || throw "k8s-minimum-refuses-older-clusters: ${builtins.toJSON (failedOn "1.29")}";

  # A stable package that refuses a version in the window would stop every
  # cluster on that version, so the bump that narrows a range fails here.
  k8s-window-stable-packages-cover-it =
    uncovered == { }
    || throw "these stable packages refuse a Kubernetes version in the window ${window.minVersion} to ${window.maxVersion}: ${builtins.toJSON uncovered}. Make the package work on it, hold the bump, or move the window in core/kubernetes.nix with a change record.";

  # Outside `supported` the build passes with one warning that names
  # upstream's range and its source. Outside the hard range it is refused.
  k8s-supported-range-warns =
    let
      above = warnings both "1.37";
      below = warnings both "1.34";
    in
    (
      refusals both "1.37" == [ ]
      && builtins.length above == 1
      && lib.hasInfix "1.35 to 1.36" (builtins.head above)
      && lib.hasInfix "the upstream support table" (builtins.head above)
      && builtins.length below == 1
      && warnings both "1.36" == [ ]
      && warnings both null == [ ]
      && builtins.length (refusals both "1.29") == 1
    )
    || throw "k8s-supported-range-warns: 1.37 ${builtins.toJSON above}, 1.34 ${builtins.toJSON below}, 1.29 ${builtins.toJSON (refusals both "1.29")}";

  # A cluster on a version this release does not support is warned once,
  # and a package warns for itself where upstream states no support. Both
  # reach `cluster.diagnostics.warnings`, which `kix check` prints.
  k8s-window-cluster-warnings =
    let
      clusterOn =
        k8sVersion:
        mkCluster [
          {
            inherit k8sVersion;
            instances.monitoring.kube-state-metrics.package = import ../../../packages/stable/kube-state-metrics;
          }
        ];
      messagesOn = v: map (w: w.message) (clusterOn v).diagnostics.warnings;
      has = needle: builtins.any (lib.hasInfix needle);
      about = builtins.filter (m: lib.hasInfix "Kubernetes" m);
    in
    (
      about (messagesOn "1.37") == [ ]
      && has "the upstream project supports or tests Kubernetes 1.37 only" (messagesOn "1.36")
      && !(has "This version of Kix supports" (messagesOn "1.36"))
      && has "Kubernetes ${window.minVersion} to ${window.maxVersion}" (messagesOn "1.38")
      && has "has not been tested on Kubernetes 1.38" (messagesOn "1.38")
      && has "Review the `kix plan` output before deploying" (
        map builtins.toJSON (clusterOn "1.38").diagnostics.warnings
      )
      && !(has "use a version of Kix" (map builtins.toJSON (clusterOn "1.38").diagnostics.warnings))
      && has "upstream project supports or tests Kubernetes 1.37 only" (messagesOn "1.35")
      && evalFails (clusterOn "1.24")
    )
    || throw "k8s-window-cluster-warnings: 1.36 ${builtins.toJSON (messagesOn "1.36")}, 1.37 ${builtins.toJSON (messagesOn "1.37")}, 1.38 ${builtins.toJSON (messagesOn "1.38")}";

  # kube-state-metrics turns off the collectors whose API the cluster's
  # Kubernetes does not serve, and its ClusterRole drops the same kinds. With no
  # version it leaves out the newest kinds. On a version that serves them
  # all, it passes no `--resources` and keeps upstream's default.
  k8s-window-kube-state-metrics-collectors =
    let
      objectsOn =
        k8sVersion:
        (mkCluster [
          {
            inherit k8sVersion;
            instances.monitoring.kube-state-metrics.package = import ../../../packages/stable/kube-state-metrics;
          }
        ]).rawManifests;
      only = kind: ms: builtins.head (builtins.filter (m: m.kind == kind) ms);
      resourcesFlag =
        v:
        let
          args = (builtins.head (only "Deployment" (objectsOn v)).spec.template.spec.containers).args;
          flags = builtins.filter (lib.hasPrefix "--resources=") args;
        in
        if flags == [ ] then
          null
        else
          lib.splitString "," (lib.removePrefix "--resources=" (builtins.head flags));
      granted = v: builtins.concatMap (r: r.resources or [ ]) (only "ClusterRole" (objectsOn v)).rules;
      mutating = "mutatingadmissionpolicies";
      validating = "validatingadmissionpolicies";
    in
    (
      resourcesFlag "1.36" == null
      && resourcesFlag null == resourcesFlag "1.35"
      && builtins.elem mutating (granted "1.36")
      && !(builtins.elem mutating (granted null))
      && !(builtins.elem mutating (resourcesFlag "1.35"))
      && builtins.elem validating (resourcesFlag "1.35")
      && builtins.elem "pods" (resourcesFlag "1.35")
      && !(builtins.elem mutating (granted "1.35"))
      && builtins.elem validating (granted "1.35")
    )
    || throw "kube-state-metrics collectors: 1.35 ${builtins.toJSON (resourcesFlag "1.35")}, 1.36 ${builtins.toJSON (resourcesFlag "1.36")}, role on 1.35 ${builtins.toJSON (granted "1.35")}";

  # A `supported` bound that is not a version is the author's error.
  k8s-supported-range-malformed-fails =
    builtins.length (refusals { supported.maxVersion = "latest"; } "1.36") == 1
    || throw "a malformed meta.k8s.supported bound was accepted";
}
