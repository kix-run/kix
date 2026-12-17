# What a chart's package says about the custom kinds the chart ships or
# renders (`kinds`), and the handles in `crds` that build custom resources
# of the kinds whose CustomResourceDefinitions the chart ships.

{ lib }:

let
  k8s = import ../core { inherit lib; };
  helmDag = import ../helm-dag.nix { inherit lib; };

  # Return the key of a kind in `kindDeclarations` and of a CRD handle.
  kindKey = group: kind: "${group}/${kind}";

  # Return how `key`, a key of the attribute set `attr`, is written in
  # Nix: `kinds.Widget` or `kinds."example.com/Widget"`.
  keyLabel = attr: key: if lib.hasInfix "/" key then "${attr}.\"${key}\"" else "${attr}.${key}";

  # Return the groups of each kind in `entries`, a list of `{ kind; group; }`,
  # by kind.
  groupsByKindOf =
    entries:
    builtins.mapAttrs (_: es: lib.unique (map (e: e.group) es)) (builtins.groupBy (e: e.kind) entries);
in

{
  # Return `{ checked; declarationOf; crdsOf; }` for a chart:
  #
  # - `checked` is true once every entry of `kinds` is valid, also the
  #   entries no object uses.
  # - `declarationOf raw` is the `_crd` record of a rendered object's kind,
  #   or null. Only a custom kind carries one.
  # - `crdsOf resources` is the `crds` attribute set for `resources`, the
  #   chart's wrapped objects after any replacement.
  chartKinds =
    {
      kinds,
      # The objects the chart rendered, after `patchResources`.
      rawResources,
      # The caller's `fail`, which names the instance.
      failChart,
      # The chart, as errors about `kinds` and `crds` name it.
      chartLabel,
      # The instance, as errors about a CRD handle name it.
      instanceLabel,
    }:
    let
      # The groups of each kind the chart ships a CustomResourceDefinition
      # for or renders an object of, by kind.
      groupsByKind =
        let
          ofCrd =
            r:
            lib.optional ((r.kind or "") == "CustomResourceDefinition" && r ? spec.names.kind) {
              kind = r.spec.names.kind;
              group = r.spec.group or "";
            };
          ofObject =
            r:
            let
              apiVersion = r.apiVersion or "";
            in
            lib.optional (lib.hasInfix "/" apiVersion) {
              inherit (r) kind;
              group = builtins.head (lib.splitString "/" apiVersion);
            };
        in
        groupsByKindOf (builtins.concatMap ofObject rawResources ++ builtins.concatMap ofCrd rawResources);

      # Return `{ group; kind; }` for `key`, a key of `kinds` or `crds`
      # (`attr`) that names a custom kind as `<Kind>` or as
      # `"<group>/<Kind>"`. `groupsOf` gives, by kind, the groups the
      # attribute set can hold: every group the chart uses for `kinds`, and
      # the groups of the shipped CRDs for `crds`. A bare kind with more than
      # one group, and a key that matches no group, stop the build. Both
      # attribute sets resolve their keys here, so they agree on what a key
      # names.
      resolveKindKey =
        { attr, groupsOf }:
        key:
        let
          parts = lib.splitString "/" key;
          kind = lib.last parts;
          groups = groupsOf.${kind} or [ ];
          keyGroup = lib.concatStringsSep "/" (lib.init parts);
          label = keyLabel attr key;
          notInChart = failChart {
            message = "${label} on ${chartLabel}: the chart has no CustomResourceDefinition or rendered resource matching `${key}`, so Kix stopped the build.";
            fix = "Check the spelling, capitalization, and API group of `${key}`, or remove `${label}`. Built-in Kubernetes kinds do not use `${attr}`.";
          };
          group =
            if lib.hasInfix "/" key then
              if builtins.elem keyGroup groups then keyGroup else notInChart
            else if groups == [ ] then
              notInChart
            else if builtins.length groups > 1 then
              failChart {
                id = "K6655";
                message = "${label} on ${chartLabel}: the chart has kind ${kind} in more than one API group (${builtins.concatStringsSep ", " groups}), so Kix cannot tell which group `${label}` refers to and stopped the build.";
                fix = "Use ${
                  builtins.concatStringsSep " or " (map (g: "`${keyLabel attr (kindKey g kind)}`") groups)
                } instead of `${label}`.";
              }
            else
              builtins.head groups;
        in
        {
          inherit group kind;
        };

      # `kinds`, checked: each kind's declaration as the typed CRD builders
      # pass it to the custom resources they build.
      kindDeclarations =
        if !builtins.isAttrs kinds then
          failChart {
            message = "${chartLabel}: `kinds` must be an attribute set keyed by resource kind, got ${builtins.typeOf kinds}. Kix stopped the build.";
            fix = "Set `kinds` to an attribute set such as `kinds.<Kind> = { holdsData = true; };`.";
          }
        else
          let
            entries = lib.mapAttrsToList (
              key: declaration:
              let
                label = keyLabel "kinds" key;
                declaredBy = "${label} on ${chartLabel}";
                inherit
                  (resolveKindKey {
                    attr = "kinds";
                    groupsOf = groupsByKind;
                  } key)
                  group
                  kind
                  ;
                unknown = builtins.attrNames (
                  removeAttrs declaration [
                    "holdsData"
                    "replaceOnChange"
                  ]
                );
              in
              if !builtins.isAttrs declaration then
                failChart {
                  message = "${declaredBy} must be an attribute set, got ${builtins.typeOf declaration}. Kix stopped the build.";
                  fix = "Set `${label}` to an attribute set with `holdsData` or `replaceOnChange`, such as `${label} = { holdsData = true; };`.";
                }
              else if unknown != [ ] then
                failChart {
                  message = "${declaredBy} sets ${
                    if builtins.length unknown == 1 then "an unknown attribute" else "unknown attributes"
                  }: ${builtins.concatStringsSep ", " unknown}. Kix stopped the build.";
                  fix = "Check the spelling or remove ${builtins.concatStringsSep ", " unknown}. `${label}` accepts only `holdsData` and `replaceOnChange`.";
                }
              else
                {
                  inherit label;
                  target = kindKey group kind;
                  # A chart's kinds declare no controller: each handle's
                  # custom resources require every chart workload instead.
                  value = k8s.declareKind {
                    fail = failChart;
                    inherit declaredBy group kind;
                    requireController = false;
                    requireHoldsData = false;
                  } declaration;
                }
            ) kinds;
            # Two keys for one kind, such as `Widget` and `"example.com/Widget"`,
            # would leave one of them unused.
            duplicates = lib.filterAttrs (_: es: builtins.length es > 1) (
              builtins.groupBy (e: e.target) entries
            );
          in
          if duplicates != { } then
            let
              target = builtins.head (builtins.attrNames duplicates);
              keys = map (e: "`${e.label}`") duplicates.${target};
            in
            failChart {
              message = "${chartLabel}: ${builtins.concatStringsSep " and " keys} both describe ${target}, so Kix stopped the build.";
              fix = "Keep only one of ${builtins.concatStringsSep " and " keys} (merge their settings if needed).";
            }
          else
            builtins.listToAttrs (map (e: lib.nameValuePair e.target e.value) entries);

      declarationOf =
        raw:
        let
          apiVersion = raw.apiVersion or "";
          group = builtins.head (lib.splitString "/" apiVersion);
        in
        if lib.hasInfix "/" apiVersion && k8s.facts.isForeignGroup apiVersion then
          let
            declaration = kindDeclarations.${kindKey group (raw.kind or "")} or null;
          in
          if declaration == null then null else k8s.crdRecordOf declaration
        else
          null;

      crdsOf =
        resources:
        let
          chartWorkloads = builtins.filter (r: helmDag.isWorkloadKind r.kind) resources;

          # Return the handle of a CRD the chart ships, shaped like the one
          # `scope.mkCRD` returns: the CRD resource with `cr` and `mkCR` under
          # `out`, or null when its spec names no group, kind, or version.
          # Each custom resource requires the CRD and every chart workload, so
          # it waits for the CRD and any admission or conversion webhook.
          handleOf =
            crdRes:
            let
              spec = crdRes.rawManifest.spec or { };
              group = spec.group or null;
              crKind = spec.names.kind or null;
              inherit (k8s.crdVersionsOf spec) version servedVersions crdScope;
            in
            if group == null || crKind == null || version == null then
              null
            else
              let
                crdLabel = "the chart's CustomResourceDefinition ${crdRes.name} in ${instanceLabel}";
                builders = k8s.mkCRDBuilders {
                  crdOrRef = crdRes;
                  declaration =
                    kindDeclarations.${kindKey group crKind} or (k8s.declareKind {
                      fail = failChart;
                      declaredBy = crdLabel;
                      kind = crKind;
                      inherit group;
                      requireController = false;
                      requireHoldsData = false;
                    } { });
                  extraRequires = chartWorkloads;
                  servedBy = crdLabel;
                  inherit version servedVersions crdScope;
                };
              in
              crdRes // { out = crdRes.out // builders; };

          # The handle of each CRD the chart ships, by `kindKey`.
          handles = builtins.listToAttrs (
            builtins.concatMap (
              crdRes:
              let
                handle = handleOf crdRes;
                spec = crdRes.rawManifest.spec or { };
              in
              lib.optional (handle != null) {
                name = kindKey spec.group spec.names.kind;
                value = handle;
              }
            ) (builtins.filter (r: r.kind == "CustomResourceDefinition") resources)
          );

          # The groups of the CRDs the chart ships, by kind.
          crdGroupsByKind = groupsByKindOf (
            map (
              target:
              let
                parts = lib.splitString "/" target;
              in
              {
                kind = lib.last parts;
                group = lib.concatStringsSep "/" (lib.init parts);
              }
            ) (builtins.attrNames handles)
          );
        in
        # Each handle under its bare kind, or under `"<group>/<Kind>"` when
        # the chart ships CRDs of the kind in more than one API group. The
        # bare kind of such a kind stays as a key whose value stops the build
        # and names the keys to use instead.
        builtins.listToAttrs (
          builtins.concatMap (
            target:
            let
              kind = lib.last (lib.splitString "/" target);
              handleOfKey =
                key:
                let
                  resolved = resolveKindKey {
                    attr = "crds";
                    groupsOf = crdGroupsByKind;
                  } key;
                in
                handles.${kindKey resolved.group resolved.kind};
              keys =
                if builtins.length crdGroupsByKind.${kind} > 1 then
                  [
                    target
                    kind
                  ]
                else
                  [ kind ];
            in
            map (key: lib.nameValuePair key (handleOfKey key)) keys
          ) (builtins.attrNames handles)
        );
    in
    {
      checked = builtins.all builtins.isAttrs (builtins.attrValues kindDeclarations);
      inherit declarationOf crdsOf;
    };
}
