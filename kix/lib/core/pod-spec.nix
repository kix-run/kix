# Read a workload's pod template, and the objects its pod spec names.
#
# Library code reads a pod template only through `podTemplateOf` and
# `podSpecOf`, so every check agrees on where a Pod and a CronJob keep theirs.
# It reads the Secrets, ConfigMaps, PersistentVolumeClaims, and
# ServiceAccount a pod spec names only through `references`, `reads`, and
# `serviceAccountOf`, so the builder checks, the cross-resource checks, the
# network policy, the Helm ordering, and the Job rerun hash agree about every
# pod. A `name` keeps its string context, so a caller can tell which Kix
# resource it came from.
{ lib }:

let
  inherit (import ./util.nix { inherit lib; }) listOr attrsOr;
  workloadKinds = import ./workload-kinds.nix { inherit lib; };
in
rec {
  # Return the pod template of a workload manifest, or `{ }` when it has none.
  # A Pod is its own template, so its `metadata` and `spec` are returned.
  podTemplateOf =
    r:
    let
      path = workloadKinds.templatePathOf (r.kind or "");
    in
    if path == null then
      {
        metadata = attrsOr (r.metadata or { });
        spec = attrsOr (r.spec or { });
      }
    else
      builtins.foldl' (acc: key: attrsOr (acc.${key} or { })) r path;

  # Return the pod spec of a workload manifest, or `{ }` when it has none.
  podSpecOf = r: attrsOr ((podTemplateOf r).spec or { });

  # Return the `securityContext` field `field` that applies to `container`
  # of pod spec `podSpec`, or null. A container's setting overrides the
  # pod's.
  securityOf =
    podSpec: container: field:
    (attrsOr (container.securityContext or null)).${field}
      or (attrsOr (podSpec.securityContext or null)).${field} or null;

  # Return whether `container` of pod spec `podSpec` may run as root. The
  # user id decides when one resolves, so `runAsUser = 0` is root even with
  # `runAsNonRoot = true`. With no user id, only `runAsNonRoot = true`
  # rules root out.
  runsAsRoot =
    podSpec: container:
    let
      uid = securityOf podSpec container "runAsUser";
    in
    if uid != null then uid == 0 else securityOf podSpec container "runAsNonRoot" != true;

  # Return one entry for each Secret or ConfigMap whose data `podSpec` reads:
  # `{ source; kind; name; key; optional; where; subPath; namespace; reflected; }`.
  #
  # `source` says where the reference sits: `env`, `envFrom`, `volume`,
  # `projected` (a projected volume's source), or `subPath`. `key` is the data
  # key the reference reads, or null when it reads the whole object
  # (`envFrom`, or a volume without keyed `items`). A volume with keyed
  # `items` gives one entry per item. A `subPath` mount into a whole-object
  # volume gives an extra entry whose key is the first path segment and whose
  # `subPath` is `{ sub; mountPath; }`. Every other entry has `subPath = null`.
  # Containers, init containers, and ephemeral containers all count.
  #
  # `namespace` is the namespace a Kix reference helper (`kix.mount`, a
  # Secret's `keyRef` or `envFrom`) recorded beside the reference, or null.
  # `reflected` is true when that helper's Secret is copied into every
  # namespace. Only a pod spec a scope builder has not sealed yet carries
  # them, because sealing strips the helpers' `_kix` records.
  reads = podSpec: (scan podSpec).reads;

  # Return `reads`, followed by one entry for each other object `podSpec`
  # names, in the same shape with `key = null`: each image pull Secret
  # (`source = "imagePullSecrets"`), each PersistentVolumeClaim volume
  # (`source = "volume"`), and the ServiceAccount
  # (`source = "serviceAccountName"`). An image pull Secret is `optional`,
  # because the kubelet pulls without a pull Secret that does not exist.
  references =
    podSpec:
    let
      s = scan podSpec;
    in
    s.reads ++ s.objects;

  # Return the name of the ServiceAccount pods of `podSpec` run as. A pod
  # spec that names none runs as its namespace's `default` ServiceAccount.
  serviceAccountOf =
    podSpec:
    (lib.findFirst (r: r.source == "serviceAccountName") { name = "default"; } (scan podSpec).objects)
    .name;

  scan =
    podSpec:
    let
      containers =
        listOr (podSpec.containers or [ ])
        ++ listOr (podSpec.initContainers or [ ])
        ++ listOr (podSpec.ephemeralContainers or [ ]);

      namespaceOf =
        fragment:
        let
          meta = attrsOr ((attrsOr fragment)._kix or null);
        in
        {
          namespace = meta.namespace or null;
          reflected = meta.reflected or false;
        };

      entry =
        source: fragment: kind: name: key: optional: where:
        {
          inherit
            source
            kind
            name
            key
            optional
            where
            ;
          subPath = null;
        }
        // namespaceOf fragment;

      # A Secret volume names its object in `secretName`; a projected Secret
      # source and every ConfigMap use `name`.
      sourceReads =
        source: volume: kind: nameField: src: where:
        let
          s = attrsOr src;
          name = s.${nameField} or null;
          optional = s.optional or false;
          keyed = builtins.filter (it: builtins.isAttrs it && it ? key) (listOr (s.items or [ ]));
        in
        if name == null then
          [ ]
        else if keyed != [ ] then
          map (it: entry source volume kind name it.key optional "${where} items") keyed
        else
          [ (entry source volume kind name null optional where) ];

      volumeReads = builtins.concatMap (
        v:
        let
          where = "volume ${v.name or "?"}";
        in
        lib.optionals (v ? secret) (sourceReads "volume" v "Secret" "secretName" v.secret where)
        ++ lib.optionals (v ? configMap) (sourceReads "volume" v "ConfigMap" "name" v.configMap where)
        ++ builtins.concatMap (
          s:
          lib.optionals (s ? secret) (sourceReads "projected" v "Secret" "name" s.secret where)
          ++ lib.optionals (s ? configMap) (sourceReads "projected" v "ConfigMap" "name" s.configMap where)
        ) (listOr ((attrsOr (v.projected or { })).sources or [ ]))
      ) (listOr (podSpec.volumes or [ ]));

      envReads = builtins.concatMap (
        c:
        builtins.concatMap (
          ev:
          let
            where = "env ${ev.name or "?"} of container ${c.name or "?"}";
            vf = attrsOr (ev.valueFrom or { });
            read =
              kind: ref:
              let
                r = attrsOr ref;
              in
              lib.optional (r ? name && r.name != null) (
                entry "env" ev kind r.name (r.key or null) (r.optional or false) where
              );
          in
          read "Secret" (vf.secretKeyRef or null) ++ read "ConfigMap" (vf.configMapKeyRef or null)
        ) (listOr (c.env or [ ]))
        ++ builtins.concatMap (
          ef:
          let
            where = "envFrom of container ${c.name or "?"}";
            read =
              kind: ref:
              let
                r = attrsOr ref;
              in
              lib.optional (r ? name && r.name != null) (
                entry "envFrom" ef kind r.name null (r.optional or false) where
              );
          in
          read "Secret" (ef.secretRef or null) ++ read "ConfigMap" (ef.configMapRef or null)
        ) (listOr (c.envFrom or [ ]))
      ) containers;

      volumesByName = builtins.listToAttrs (
        map (v: lib.nameValuePair (v.name or "") v) (listOr (podSpec.volumes or [ ]))
      );

      # A subPath into a Secret or ConfigMap volume without `items` names a
      # key by its first path segment.
      subPathReads = builtins.concatMap (
        c:
        builtins.concatMap (
          m:
          let
            v = volumesByName.${m.name or ""} or { };
            sub = m.subPath or "";
            whole = src: listOr ((attrsOr src).items or [ ]) == [ ];
            read =
              kind: src: name:
              entry "subPath" v kind name (builtins.head (lib.splitString "/" sub)) (src.optional or false
              ) "container ${c.name or "?"}"
              // {
                subPath = {
                  inherit sub;
                  mountPath = m.mountPath or "?";
                };
              };
          in
          if sub == "" then
            [ ]
          else if v ? secret && (v.secret.secretName or null) != null && whole v.secret then
            [ (read "Secret" v.secret v.secret.secretName) ]
          else if v ? configMap && (v.configMap.name or null) != null && whole v.configMap then
            [ (read "ConfigMap" v.configMap v.configMap.name) ]
          else
            [ ]
        ) (listOr (c.volumeMounts or [ ]))
      ) containers;

      pullSecrets = map (ps: entry "imagePullSecrets" ps "Secret" ps.name null true "imagePullSecrets") (
        builtins.filter (ps: builtins.isAttrs ps && (ps.name or null) != null) (
          listOr (podSpec.imagePullSecrets or [ ])
        )
      );

      claims = builtins.concatMap (
        v:
        let
          claim = attrsOr (v.persistentVolumeClaim or null);
        in
        lib.optional ((claim.claimName or null) != null) (
          entry "volume" v "PersistentVolumeClaim" claim.claimName null false "volume ${v.name or "?"}"
        )
      ) (listOr (podSpec.volumes or [ ]));

      serviceAccount = lib.optional ((podSpec.serviceAccountName or null) != null) (
        entry "serviceAccountName" null "ServiceAccount" podSpec.serviceAccountName null false
          "serviceAccountName"
        // {
          namespace = (attrsOr (podSpec._kix or null)).serviceAccountNamespace or null;
        }
      );
    in
    {
      reads = envReads ++ volumeReads ++ subPathReads;
      objects = pullSecrets ++ claims ++ serviceAccount;
    };
}
