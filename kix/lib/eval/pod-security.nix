# Check rendered pod templates against the Kubernetes Pod Security Standards
# (https://kubernetes.io/docs/concepts/security/pod-security-standards/).
#
# When a namespace sets `pod-security.kubernetes.io/enforce`, Kubernetes
# rejects pods that violate that level. `violations` inspects a manifest's pod
# template at a given level and returns each disallowed field with the value
# to set.
#
# Checked fields:
#   - baseline: host namespaces, privileged containers, Windows HostProcess,
#     hostPath volumes, host ports, capabilities outside the baseline set,
#     Unconfined seccomp profiles, and non-Default /proc mounts.
#   - restricted (in addition to baseline): volume types,
#     allowPrivilegeEscalation, runAsNonRoot, runAsUser 0, seccomp profiles,
#     and capabilities.
#
# `violations` does not check AppArmor, SELinux options, sysctls, or Windows
# restricted-level exemptions (`spec.os.name: windows`). Cluster admission
# enforces them at deploy time.
#
# `needs` reads the controls a pod template uses that some level refuses,
# AppArmor, SELinux, and sysctls included.

{ lib }:

let
  inherit (import ../core/util.nix { inherit lib; }) attrsOr listOr plain;
  workloadKinds = import ../core/workload-kinds.nix { inherit lib; };
  podSpecReader = import ../core/pod-spec.nix { inherit lib; };

  # Return the pod spec of a built-in pod kind's manifest, or null for any
  # other manifest.
  podSpecOf = m: if workloadKinds.isPodKind m then podSpecReader.podSpecOf m else null;

  baselineCapabilities = [
    "AUDIT_WRITE"
    "CHOWN"
    "DAC_OVERRIDE"
    "FOWNER"
    "FSETID"
    "KILL"
    "MKNOD"
    "NET_BIND_SERVICE"
    "SETFCAP"
    "SETGID"
    "SETPCAP"
    "SETUID"
    "SYS_CHROOT"
  ];

  restrictedVolumeTypes = [
    "configMap"
    "csi"
    "downwardAPI"
    "emptyDir"
    "ephemeral"
    "image"
    "persistentVolumeClaim"
    "projected"
    "secret"
  ];

  # SELinux types the baseline level allows. User and role must be unset.
  allowedSeLinuxTypes = [
    ""
    "container_t"
    "container_init_t"
    "container_kvm_t"
    "container_engine_t"
  ];

  # Sysctls the baseline level allows.
  safeSysctls = [
    "kernel.shm_rmid_forced"
    "net.ipv4.ip_local_port_range"
    "net.ipv4.ip_local_reserved_ports"
    "net.ipv4.ip_unprivileged_port_start"
    "net.ipv4.ping_group_range"
    "net.ipv4.tcp_fin_timeout"
    "net.ipv4.tcp_keepalive_intvl"
    "net.ipv4.tcp_keepalive_probes"
    "net.ipv4.tcp_keepalive_time"
    "net.ipv4.tcp_syncookies"
  ];

  # Return the values of an SELinux context that baseline refuses: the type,
  # or `user:<user>` and `role:<role>`.
  seLinuxValues =
    options:
    let
      o = attrsOr options;
      type = o.type or "";
    in
    lib.optional (!(builtins.elem type allowedSeLinuxTypes)) (plain type)
    ++ lib.optional ((o.user or "") != "") "user:${plain o.user}"
    ++ lib.optional ((o.role or "") != "") "role:${plain o.role}";

  podWhere = "pod";

  containersOf =
    pod:
    map (c: {
      where = "container '${plain (c.name or "?")}'";
      sc = attrsOr (c.securityContext or null);
      inherit c;
    }) (listOr (pod.containers or null))
    ++ map (c: {
      where = "init container '${plain (c.name or "?")}'";
      sc = attrsOr (c.securityContext or null);
      inherit c;
    }) (listOr (pod.initContainers or null));

  podSc = pod: attrsOr (pod.securityContext or null);

  baseline =
    pod:
    let
      podContext = podSc pod;
      containers = containersOf pod;
      perContainer =
        f:
        lib.concatMap (
          x:
          map (problem: {
            inherit (x) where;
            inherit problem;
          }) (f x)
        ) containers;
    in
    map
      (field: {
        where = podWhere;
        problem = "${field} is true; remove it";
      })
      (
        builtins.filter (f: pod.${f} or false == true) [
          "hostNetwork"
          "hostPID"
          "hostIPC"
        ]
      )
    ++ lib.optional ((attrsOr (podContext.windowsOptions or null)).hostProcess or false == true) {
      where = podWhere;
      problem = "securityContext.windowsOptions.hostProcess is true; remove it";
    }
    ++ lib.optional ((attrsOr (podContext.seccompProfile or null)).type or null == "Unconfined") {
      where = podWhere;
      problem = "securityContext.seccompProfile.type is Unconfined; set RuntimeDefault";
    }
    ++ map (v: {
      where = podWhere;
      problem = "volume '${plain (v.name or "?")}' is a hostPath volume; use another volume type";
    }) (builtins.filter (v: v ? hostPath) (listOr (pod.volumes or null)))
    ++ perContainer (
      { c, sc, ... }:
      let
        added = listOr ((attrsOr (sc.capabilities or null)).add or null);
      in
      lib.optional (sc.privileged or false == true) "securityContext.privileged is true; remove it"
      ++ lib.optional (
        (attrsOr (sc.windowsOptions or null)).hostProcess or false == true
      ) "securityContext.windowsOptions.hostProcess is true; remove it"
      ++ lib.optional (
        (attrsOr (sc.seccompProfile or null)).type or null == "Unconfined"
      ) "securityContext.seccompProfile.type is Unconfined; set RuntimeDefault"
      ++ lib.optional (
        !(builtins.elem (sc.procMount or null) [
          null
          "Default"
        ])
      ) "securityContext.procMount is ${plain sc.procMount}; remove it"
      ++ map (cap: "securityContext.capabilities.add has ${plain cap}; remove it") (
        builtins.filter (cap: !(builtins.elem cap baselineCapabilities)) added
      )
      ++ map (
        p: "port ${toString (p.containerPort or "?")} sets hostPort ${toString p.hostPort}; remove it"
      ) (builtins.filter (p: (p.hostPort or 0) != 0) (listOr (c.ports or null)))
    );

  # Check restricted-only fields so `baseline pod ++ restricted pod` does not
  # duplicate findings.
  restricted =
    pod:
    let
      podContext = podSc pod;
      containers = containersOf pod;
      perContainer =
        f:
        lib.concatMap (
          x:
          map (problem: {
            inherit (x) where;
            inherit problem;
          }) (f x)
        ) containers;
      podSeccomp = (attrsOr (podContext.seccompProfile or null)).type or null;
    in
    map
      (v: {
        where = podWhere;
        problem = "volume '${plain (v.name or "?")}' is of type ${
          builtins.concatStringsSep ", " (builtins.attrNames (removeAttrs v [ "name" ]))
        }; use one of ${builtins.concatStringsSep ", " restrictedVolumeTypes}";
      })
      (
        builtins.filter (
          v:
          !(v ? hostPath)
          && builtins.any (t: !(builtins.elem t restrictedVolumeTypes)) (
            builtins.attrNames (removeAttrs v [ "name" ])
          )
        ) (listOr (pod.volumes or null))
      )
    ++ lib.optional (podContext.runAsNonRoot or null == false) {
      where = podWhere;
      problem = "securityContext.runAsNonRoot is false; set it to true";
    }
    ++ lib.optional (podContext.runAsUser or null == 0) {
      where = podWhere;
      problem = "securityContext.runAsUser is 0; set a non-zero user";
    }
    ++ perContainer (
      { sc, ... }:
      let
        capabilities = attrsOr (sc.capabilities or null);
        added = listOr (capabilities.add or null);
      in
      lib.optional (sc.allowPrivilegeEscalation or null != false)
        "securityContext.allowPrivilegeEscalation is ${
          if sc.allowPrivilegeEscalation or null == true then "true" else "unset"
        }; set it to false"
      ++ lib.optional (
        sc.runAsNonRoot or null == false
      ) "securityContext.runAsNonRoot is false; set it to true"
      ++
        lib.optional (sc.runAsNonRoot or null == null && podContext.runAsNonRoot or null == null)
          "securityContext.runAsNonRoot is unset here and on the pod; set it to true on the container or in the pod's securityContext"
      ++ lib.optional (sc.runAsUser or null == 0) "securityContext.runAsUser is 0; set a non-zero user"
      ++
        lib.optional (((attrsOr (sc.seccompProfile or null)).type or null) == null && podSeccomp == null)
          "securityContext.seccompProfile.type is unset here and on the pod; set RuntimeDefault (or Localhost) on the container or in the pod's securityContext"
      ++ lib.optional (
        !(builtins.elem "ALL" (listOr (capabilities.drop or null)))
      ) "securityContext.capabilities.drop does not include ALL; set it to [ \"ALL\" ]"
      ++ map (
        cap:
        "securityContext.capabilities.add has ${plain cap}; remove it (only NET_BIND_SERVICE is allowed)"
      ) (builtins.filter (cap: cap != "NET_BIND_SERVICE" && builtins.elem cap baselineCapabilities) added)
    );
  # Return the controls a pod template uses that some Pod Security level
  # refuses and that a workload may legitimately need. Fields that only
  # harden a pod, such as an unset `allowPrivilegeEscalation`, are not
  # needs.
  needsOfTemplate =
    template:
    let
      pod = attrsOr (template.spec or null);
      podContext = podSc pod;
      annotations = attrsOr ((attrsOr (template.metadata or null)).annotations or null);
      need = where: control: value: { inherit where control value; };
      podNeed = control: value: need podWhere control value;
      volumes = listOr (pod.volumes or null);
      allContainers =
        listOr (pod.containers or null)
        ++ listOr (pod.initContainers or null)
        ++ listOr (pod.ephemeralContainers or null);
      # A hostPath volume is read-only when every mount of it is.
      mountsOf =
        volName:
        builtins.filter (m: (m.name or null) == volName) (
          lib.concatMap (c: listOr (c.volumeMounts or null)) allContainers
        );
      hostPathNeed =
        v:
        let
          mounts = mountsOf (v.name or null);
        in
        podNeed "hostPath" {
          path = plain ((attrsOr v.hostPath).path or "");
          readOnly = mounts != [ ] && builtins.all (m: m.readOnly or false == true) mounts;
        };
      otherVolumeTypes =
        v:
        builtins.filter (t: !(builtins.elem t restrictedVolumeTypes)) (
          builtins.attrNames (removeAttrs v [ "name" ])
        );
      unconfined = profile: (attrsOr profile).type or null == "Unconfined";
      containerNeeds =
        {
          where,
          sc,
          c,
        }:
        let
          added = listOr ((attrsOr (sc.capabilities or null)).add or null);
          appArmorAnnotation =
            annotations."container.apparmor.security.beta.kubernetes.io/${plain (c.name or "")}" or null;
        in
        map (control: need where control true) (
          lib.optional (sc.privileged or false == true) "privileged"
          ++ lib.optional ((attrsOr (sc.windowsOptions or null)).hostProcess or false == true) "hostProcess"
          ++ lib.optional (sc.allowPrivilegeEscalation or null == true) "allowPrivilegeEscalation"
          ++ lib.optional (podSpecReader.runsAsRoot pod c) "runAsRoot"
        )
        ++ lib.optional (unconfined (sc.seccompProfile or null)) (need where "seccompProfile" "Unconfined")
        ++ lib.optional (unconfined (sc.appArmorProfile or null) || appArmorAnnotation == "unconfined") (
          need where "appArmorProfile" "Unconfined"
        )
        ++ lib.optional (
          !(builtins.elem (sc.procMount or null) [
            null
            "Default"
          ])
        ) (need where "procMount" (plain sc.procMount))
        ++ map (need where "seLinuxOptions") (seLinuxValues (sc.seLinuxOptions or null))
        ++ map (cap: need where "capabilities" (plain cap)) (lib.unique added)
        ++ map (p: need where "hostPorts" p.hostPort) (
          builtins.filter (p: (p.hostPort or 0) != 0) (listOr (c.ports or null))
        );
    in
    map (control: podNeed control true) (
      builtins.filter (f: pod.${f} or false == true) [
        "hostNetwork"
        "hostPID"
        "hostIPC"
      ]
      ++ lib.optional (
        (attrsOr (podContext.windowsOptions or null)).hostProcess or false == true
      ) "hostProcess"
    )
    ++ lib.optional (unconfined (podContext.seccompProfile or null)) (
      podNeed "seccompProfile" "Unconfined"
    )
    ++ lib.optional (unconfined (podContext.appArmorProfile or null)) (
      podNeed "appArmorProfile" "Unconfined"
    )
    ++ map (podNeed "seLinuxOptions") (seLinuxValues (podContext.seLinuxOptions or null))
    ++ map (sysctl: podNeed "sysctls" (plain (sysctl.name or ""))) (
      builtins.filter (sysctl: !(builtins.elem (sysctl.name or "") safeSysctls)) (
        listOr (podContext.sysctls or null)
      )
    )
    ++ map hostPathNeed (builtins.filter (v: v ? hostPath) volumes)
    ++ lib.concatMap (v: map (podNeed "volumeTypes") (otherVolumeTypes v)) (
      builtins.filter (v: !(v ? hostPath)) volumes
    )
    ++ lib.concatMap containerNeeds (
      containersOf pod
      ++ map (c: {
        where = "ephemeral container '${plain (c.name or "?")}'";
        sc = attrsOr (c.securityContext or null);
        inherit c;
      }) (listOr (pod.ephemeralContainers or null))
    );
in
{
  inherit baselineCapabilities;

  # Name the Kubernetes release whose Pod Security Standards `violations`
  # implements. Namespaces pin `pod-security.kubernetes.io/enforce-version`
  # to it, so a newer Kubernetes enforces the same rules this file checks.
  standardsVersion = "v1.36";

  # The controls `needs` reports, and that a package may give reasons for.
  controls = [
    "allowPrivilegeEscalation"
    "appArmorProfile"
    "capabilities"
    "hostIPC"
    "hostNetwork"
    "hostPID"
    "hostPath"
    "hostPorts"
    "hostProcess"
    "privileged"
    "procMount"
    "runAsRoot"
    "seLinuxOptions"
    "seccompProfile"
    "sysctls"
    "volumeTypes"
  ];

  # The controls whose needs carry values a reason can name: a capability, a
  # host path, a host port, a volume type, a sysctl, or an SELinux value.
  keyedControls = [
    "capabilities"
    "hostPath"
    "hostPorts"
    "seLinuxOptions"
    "sysctls"
    "volumeTypes"
  ];

  # Return the key a reason uses for the value of a need: the path of a
  # hostPath, the port number as a string, or the value itself.
  keyOf = n: if n.control == "hostPath" then n.value.path else toString n.value;

  # Return the controls `manifest`'s pod template needs, as
  # `[ { where, control, value } ]`, or `[ ]` for a manifest that is not a
  # built-in pod kind. `control` is a pod spec field name from the Pod
  # Security Standards, or `runAsRoot` for a container that may run as user
  # 0. `value` is `true`, a capability name, a host port, a volume type,
  # a profile type, or `{ path, readOnly }` for a hostPath volume.
  needs =
    manifest:
    if workloadKinds.isPodKind manifest then
      needsOfTemplate (podSpecReader.podTemplateOf manifest)
    else
      [ ];

  # Return Pod Security Standards violations for `manifest` at `level`
  # ("privileged", "baseline", or "restricted") as `[ { where, problem } ]`.
  violations =
    level: manifest:
    let
      pod = podSpecOf manifest;
    in
    if pod == null || level == "privileged" then
      [ ]
    else if level == "baseline" then
      baseline pod
    else
      baseline pod ++ restricted pod;
}
