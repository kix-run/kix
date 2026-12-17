# Match what an instance's pods need against what the cluster approves.
#
# A need is `{ control, value, ... }` as `pod-security.nix` `needs` returns
# it, or a `clusterAdmin` need read from the instance's RBAC objects. The
# cluster's floor (`cluster.podSecurity`) allows some needs without
# approval. Every other need must be approved in
# `instances.<ns>.<name>.approve`, and every approval must match a need.

{ lib }:

let
  inherit (import ../core/util.nix { inherit lib; }) plain;
  podSecurity = import ./pod-security.nix { inherit lib; };

  # Order the Pod Security levels from most to least permissive.
  levels = [
    "privileged"
    "baseline"
    "restricted"
  ];
  rank = level: lib.lists.findFirstIndex (l: l == level) 0 levels;

  # Controls approved with `true`.
  flagControls = [
    "allowPrivilegeEscalation"
    "appArmorProfile"
    "clusterAdmin"
    "hostIPC"
    "hostNetwork"
    "hostPID"
    "hostProcess"
    "privileged"
    "procMount"
    "runAsRoot"
    "seccompProfile"
  ];

  # Controls approved with a list of values.
  listControls = [
    "capabilities"
    "hostPath"
    "hostPorts"
    "seLinuxOptions"
    "sysctls"
    "volumeTypes"
  ];

  # Return the most restrictive Pod Security level that allows `need`.
  # `clusterAdmin` is not a pod setting, so every level allows it.
  levelOf =
    need:
    if need.control == "clusterAdmin" then
      "restricted"
    else if need.control == "capabilities" then
      if need.value == "NET_BIND_SERVICE" then
        "restricted"
      else if builtins.elem need.value podSecurity.baselineCapabilities then
        "baseline"
      else
        "privileged"
    else if
      builtins.elem need.control [
        "runAsRoot"
        "allowPrivilegeEscalation"
        "volumeTypes"
      ]
    then
      "baseline"
    else
      "privileged";

  # Return true when `path` is `prefix` or lies under it.
  underPrefix =
    prefix: path:
    let
      p = lib.removeSuffix "/" prefix;
    in
    p == "" || path == p || lib.hasPrefix "${p}/" path;

  # Return the hostPath approvals as `[ { path, write } ]`.
  hostPathEntries =
    approve:
    map (
      e:
      if builtins.isString e then
        {
          path = e;
          write = false;
        }
      else
        { write = false; } // e
    ) (approve.hostPath or [ ]);

  # Return true when `approve` covers `need`. A hostPath approval covers
  # every path under it, and a read-write mount needs `write = true`.
  covers =
    approve: need:
    if need.control == "hostPath" then
      builtins.any (e: underPrefix e.path need.value.path && (need.value.readOnly or false || e.write)) (
        hostPathEntries approve
      )
    else if builtins.elem need.control listControls then
      builtins.elem need.value (approve.${need.control} or [ ])
    else
      (approve.${need.control} or false) == true;

  # Return each approval in `approve` as `{ control, value }`, where `value`
  # is `true` for a flag, an entry of a list, or a hostPath entry.
  entriesOf =
    approve:
    lib.concatMap (
      control:
      if control == "hostPath" then
        map (e: {
          inherit control;
          value = e;
        }) (hostPathEntries approve)
      else if builtins.elem control listControls then
        map (value: { inherit control value; }) (approve.${control} or [ ])
      else
        lib.optional ((approve.${control} or false) == true) {
          inherit control;
          value = true;
        }
    ) (flagControls ++ listControls);

  # Return true when approval `entry` matches some need in `needs`. A
  # read-only hostPath entry does not match a writable mount under it.
  entryUsed =
    needs: entry:
    builtins.any (
      need:
      need.control == entry.control
      && (
        if entry.control == "hostPath" then
          underPrefix entry.value.path need.value.path && (need.value.readOnly or false || entry.value.write)
        else if builtins.elem entry.control listControls then
          need.value == entry.value
        else
          true
      )
    ) needs;

  # Turn a package's `scope.createdPods` declarations into needs. A control
  # with values names each value as a key; a hostPath has no read-only flag,
  # so it is matched by path alone.
  createdPodNeeds =
    declared:
    lib.concatLists (
      lib.mapAttrsToList (
        control: v:
        if builtins.isAttrs v then
          lib.mapAttrsToList (key: reason: {
            inherit control reason;
            where = "created pods";
            value =
              if control == "hostPath" then
                {
                  path = key;
                  readOnly = true;
                }
              else if control == "hostPorts" then
                lib.toIntBase10 key
              else
                key;
          }) v
        else
          [
            {
              inherit control;
              where = "created pods";
              value = true;
              reason = v;
            }
          ]
      ) declared
    );

  # Return the reason a package gave for `need` on a workload, or null.
  reasonOf =
    reasons: need:
    let
      r = reasons.${need.control} or null;
    in
    if builtins.isAttrs r then r.${podSecurity.keyOf need} or null else r;

  # Describe a need's value for an error: a path with its mode, a port, a
  # name, or nothing for a flag.
  describeValue =
    need:
    if need.control == "hostPath" then
      "${need.value.path} (${if need.value.readOnly or false then "read-only" else "read-write"})"
    else if need.value == true then
      ""
    else
      plain need.value;

  # Render approval entries `[ { created, control, value } ]` as Nix for the
  # error's `Add:` line.
  renderEntries =
    entries:
    let
      renderValue =
        control: v:
        if control == "hostPath" then
          if v.write then "{ path = ${builtins.toJSON v.path}; write = true; }" else builtins.toJSON v.path
        else
          builtins.toJSON v;
      renderControl =
        control: es:
        if builtins.elem control listControls then
          "${control} = [ ${lib.concatMapStringsSep " " (e: renderValue control e.value) es} ];"
        else
          "${control} = true;";
      body =
        es: lib.concatStringsSep " " (lib.mapAttrsToList renderControl (lib.groupBy (e: e.control) es));
      own = builtins.filter (e: !e.created) entries;
      created = builtins.filter (e: e.created) entries;
    in
    "{ ${
      lib.concatStringsSep " " (
        lib.optional (own != [ ]) (body own)
        ++ lib.optional (created != [ ]) "createdPods = { ${body created} };"
      )
    } }";

  # Return the approval entries that cover `needs`. A hostPath entry names
  # each path, with `write` when some mount of it writes.
  entriesFor =
    created: needs:
    let
      allPaths = lib.unique (map (n: n.value.path) (builtins.filter (n: n.control == "hostPath") needs));
      writes =
        p:
        builtins.any (
          n: n.control == "hostPath" && n.value.path == p && !(n.value.readOnly or false)
        ) needs;
      # Leave out a path that another suggested path already covers.
      paths = builtins.filter (
        p: !(builtins.any (q: q != p && underPrefix q p && (writes q || !(writes p))) allPaths)
      ) allPaths;
      others = lib.unique (
        map (n: {
          inherit (n) control;
          value = if builtins.elem n.control listControls then n.value else true;
        }) (builtins.filter (n: n.control != "hostPath") needs)
      );
    in
    map (e: e // { inherit created; }) (
      map (p: {
        control = "hostPath";
        value = {
          path = p;
          write = writes p;
        };
      }) paths
      ++ others
    );

  # Return true when an RBAC rule grants every verb on every resource in
  # every API group.
  isAllWildcard =
    rule:
    builtins.all (field: builtins.elem "*" (lib.toList (rule.${field} or [ ]))) [
      "apiGroups"
      "resources"
      "verbs"
    ];
in
{
  inherit
    levels
    rank
    levelOf
    covers
    flagControls
    listControls
    createdPodNeeds
    ;

  # Return what `manifest` needs: the controls its pod template uses, or
  # `clusterAdmin` for a ClusterRoleBinding to `cluster-admin` and a
  # ClusterRole that grants every verb on every resource.
  needsOf =
    manifest:
    let
      kind = manifest.kind or null;
      clusterAdmin =
        if kind == "ClusterRoleBinding" then
          (manifest.roleRef.kind or null) == "ClusterRole"
          && (manifest.roleRef.name or null) == "cluster-admin"
        else if kind == "ClusterRole" then
          builtins.any isAllWildcard (lib.toList (manifest.rules or [ ]))
        else
          false;
    in
    if clusterAdmin then
      [
        {
          where = kind;
          control = "clusterAdmin";
          value = true;
        }
      ]
    else
      podSecurity.needs manifest;

  # Return the approvals in `approve`, its `createdPods` included, as
  # `[ { control, value } ]`.
  approvalNeeds = approve: entriesOf approve ++ entriesOf (approve.createdPods or { });

  # The keys `instances.<ns>.<name>.approve` accepts, besides `createdPods`.
  controls = flagControls ++ listControls;

  # Return true when the floor `floor` refuses `need` without an approval.
  required = floor: need: need.control == "clusterAdmin" || rank (levelOf need) < rank floor;

  # Return the most permissive level `needs` require, or `floor` when they
  # require nothing more permissive.
  levelFor =
    floor: needs:
    builtins.foldl' (acc: n: if rank (levelOf n) < rank acc then levelOf n else acc) floor needs;

  # Check one instance. `workloads` is `[ { kind, name, needs, reasons } ]`,
  # `createdPods` the instance's `scope.createdPods` declarations, and
  # `approve` its `approve` option. Return
  # `{ missing, unused }`:
  # - `missing`: `[ { object, need, reason } ]`, needs the floor refuses
  #   and nothing approves.
  # - `unused`: approval entries that match no need, as
  #   `{ created, allowed, control, value }`. `allowed` is true when the
  #   entry matches only needs the floor allows.
  check =
    {
      floor,
      workloads,
      createdPods,
      approve,
    }:
    let
      rendered = lib.concatMap (
        w:
        map (need: {
          inherit need;
          object = "${w.kind}/${w.name}";
          reason = reasonOf w.reasons need;
        }) w.needs
      ) workloads;
      created = map (need: {
        inherit need;
        object = "created pods";
        inherit (need) reason;
      }) (createdPodNeeds createdPods);
      createdApprove = approve.createdPods or { };
      isRequired = need: need.control == "clusterAdmin" || rank (levelOf need) < rank floor;
      missingIn =
        approval: items: builtins.filter (i: isRequired i.need && !(covers approval i.need)) items;
      # An approval is used when it matches a need the floor refuses. One
      # that matches only needs the floor allows is reported with
      # `allowed = true`.
      unusedIn =
        isCreated: approval: needs:
        lib.concatMap (
          e:
          lib.optional (!(entryUsed (builtins.filter isRequired needs) e)) (
            e
            // {
              created = isCreated;
              allowed = entryUsed needs e;
            }
          )
        ) (entriesOf approval);
    in
    {
      missing = missingIn approve rendered ++ missingIn createdApprove created;
      unused =
        unusedIn false approve (map (i: i.need) rendered)
        ++ unusedIn true createdApprove (map (i: i.need) created);
    };

  # Return the error text for an instance whose needs lack approval. The
  # error record names the instance, so the text names it only in the
  # `Set:` line. `missing` is the `missing` list `check` returns.
  missingMessage =
    {
      instance,
      missing,
      approve,
      unused ? [ ],
    }:
    let
      needs = map (m: m.need) missing;
      count = builtins.length (lib.unique (map (n: n.control) needs));
      # One block per object, one line per control with its values, and the
      # package's reasons under it.
      byObject = lib.groupBy (m: m.object) missing;
      controlLine =
        ms:
        let
          values = lib.unique (builtins.filter (v: v != "") (map (m: describeValue m.need) ms));
          reasons = lib.unique (map (m: if m.reason == null then "(no reason given)" else m.reason) ms);
        in
        "\n    ${(builtins.head ms).need.control}${
          lib.optionalString (values != [ ]) " ${lib.concatStringsSep ", " values}"
        }"
        + lib.concatMapStrings (r: "\n        ${r}") reasons;
      objectBlock =
        object:
        "\n  ${object}:"
        + lib.concatMapStrings controlLine (
          builtins.attrValues (lib.groupBy (m: m.need.control) byObject.${object})
        );
      isUnused =
        e: builtins.any (u: u.created == e.created && u.control == e.control && u.value == e.value) unused;
      kept = builtins.filter (e: !(isUnused e)) (
        map (e: e // { created = false; }) (entriesOf approve)
        ++ map (e: e // { created = true; }) (entriesOf (approve.createdPods or { }))
      );
      added =
        entriesFor false (map (m: m.need) (builtins.filter (m: m.object != "created pods") missing))
        ++ entriesFor true (map (m: m.need) (builtins.filter (m: m.object == "created pods") missing));
    in
    "This instance needs cluster approval for ${toString count} setting${
      lib.optionalString (count != 1) "s"
    }, so Kix stopped evaluation:"
    + lib.concatMapStrings objectBlock (lib.unique (map (m: m.object) missing))
    + "\nSet:  instances.${
      builtins.replaceStrings [ "/" ] [ "." ] instance
    }.approve = ${renderEntries (kept ++ added)};";
}
