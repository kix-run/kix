# Tests for auto-instantiating a catalog package that runs once per cluster
# (`meta.onePerCluster`, or a meta.roles claim).
# Auto-instantiation needs a namespace for it (the catalog entry's
# `namespace`, or `autoNamespace`), refuses to place it beside its only
# consumer (eval/auto.nix besideConsumerRefusals), and refuses a cluster
# that would place it in more than one namespace (spreadRefusals). A declared instance that answers the dependency serves
# every namespace. A declared instance of the package that does not answer
# the consumer is refused by onePerCluster. Two instances that
# render the same cluster-scoped object, such as a CRD, fail evaluation
# (eval/checks/shared-objects.nix).

{
  lib,
  mkCluster,
  mkClusterCaught,
  mkCmPackage,
  manifests,
  ofKind,
  byName,
  eval,
  ...
}:

let
  singleton = mkCmPackage {
    name = "op";
    metaExtra = {
      defaultAliases = [ "op" ];
      onePerCluster = "Two would change the same objects.";
    };
    out.who = "op";
  };

  # The same package without the marker: a plain catalog dependency, placed
  # once per requesting namespace.
  plain = mkCmPackage {
    name = "op";
    metaExtra.defaultAliases = [ "op" ];
    out.who = "op";
  };

  # A package that requires `op` and records the instance it got as
  # `<namespace>/<out.who>`.
  mkConsumer = name: {
    meta.version = "test";
    build =
      {
        self,
        scope,
        op,
        ...
      }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          inherit name;
          extra.data.who = "${op._meta.namespaceName or "?"}/${op.out.who}";
        };
        root = self.cm;
      };
  };

  consumer = mkConsumer "consumer";

  # A plain catalog package that requires `op`. Each namespace that demands
  # `mid` gets its own copy, which then demands `op`.
  middle = {
    meta = {
      version = "test";
      defaultAliases = [ "mid" ];
    };
    build =
      {
        self,
        scope,
        op,
        ...
      }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "mid";
        };
        root = self.cm;
      };
  };

  midConsumer = {
    meta.version = "test";
    build =
      {
        self,
        scope,
        mid,
        ...
      }:
      {
        cm = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "mc";
        };
        root = self.cm;
      };
  };

  fails = cluster: !(builtins.tryEval (builtins.deepSeq (manifests cluster) true)).success;

  opNamespaces =
    ms:
    builtins.sort (a: b: a < b) (
      map (m: m.metadata.namespace) (builtins.filter (m: m.metadata.name == "op") (ofKind "ConfigMap" ms))
    );

  whoIn =
    ns: ms:
    (lib.findFirst (m: m.metadata.namespace == ns) { } (
      builtins.filter (m: m.metadata.name == "consumer") (ofKind "ConfigMap" ms)
    )).data.who or "missing";

  catalogWith = package: { availablePackages.op.package = package; };

  # A package that ships one CRD, with `metaExtra` merged into its meta. It
  # answers `op`, so `consumer` can depend on it.
  mkCrdOwner = metaExtra: {
    meta = {
      version = "test";
      defaultAliases = [ "op" ];
    }
    // metaExtra;
    build =
      { self, scope, ... }:
      {
        widgets = scope.mkCRD {
          controller = null;
          holdsData = false;
          spec = {
            group = "example.test";
            names = {
              kind = "Widget";
              plural = "widgets";
            };
            scope = "Namespaced";
            versions = [
              {
                name = "v1";
                served = true;
                storage = true;
                schema.openAPIV3Schema.type = "object";
              }
            ];
          };
        };
        root = {
          resource = self.widgets;
          out.who = "op";
        };
      };
  };

in
{
  # A singleton that would land beside its only consumer is refused. A
  # plain catalog package, autoNamespace, or a catalog namespace are not.
  # tryEval drops the message, which starts with the change record id.
  singleton-auto-beside-consumer-refused =
    (
      fails (mkCluster [
        (catalogWith singleton)
        { instances.a.consumer.package = consumer; }
      ])
      && !fails (mkCluster [
        (catalogWith plain)
        { instances.a.consumer.package = consumer; }
      ])
      && !fails (mkCluster [
        (catalogWith singleton)
        {
          autoNamespace = "ops";
          instances.a.consumer.package = consumer;
        }
      ])
      && !fails (mkCluster [
        {
          availablePackages.op = {
            package = singleton;
            namespace = "ops";
          };
          instances.a.consumer.package = consumer;
        }
      ])
    )
    || throw "beside-consumer refusal: a singleton beside its consumer evaluated, or a control failed";

  # With no instance anywhere, two consumers in one namespace pull the
  # singleton into the catalog entry's namespace once, and both share it.
  singleton-auto-one-namespace-instantiates =
    let
      ms = manifests (mkCluster [
        {
          availablePackages.op = {
            package = singleton;
            namespace = "ops";
          };
          instances.a.consumer.package = consumer;
          instances.a.other.package = mkConsumer "other";
        }
      ]);
    in
    (opNamespaces ms == [ "ops" ] && whoIn "a" ms == "ops/op")
    || throw "singleton not auto-instantiated once: ${builtins.toJSON (opNamespaces ms)}";

  # Consumers in a and b with no declared instance: auto-instantiation would
  # place op in both namespaces, so the cluster is refused.
  singleton-auto-two-namespaces-fail =
    fails (mkCluster [
      (catalogWith singleton)
      {
        instances.a.consumer.package = consumer;
        instances.b.consumer.package = consumer;
      }
    ])
    || throw "a singleton demanded from two namespaces evaluated";

  # A meta.roles claim makes a catalog package one per cluster too, also when
  # the demand names the package rather than the role.
  singleton-auto-role-claimer-two-namespaces-fail =
    let
      claimer = mkCmPackage {
        name = "op";
        metaExtra = {
          defaultAliases = [ "op" ];
          roles = [ "snapshotController" ];
        };
        out.who = "op";
      };
    in
    fails (mkCluster [
      (catalogWith claimer)
      {
        instances.a.consumer.package = consumer;
        instances.b.consumer.package = consumer;
      }
    ])
    || throw "a role-claiming catalog package demanded from two namespaces evaluated";

  # mid floats into a and b and requires op in each, which would place op
  # twice.
  singleton-auto-transitive-two-namespaces-fail =
    fails (mkCluster [
      {
        availablePackages = {
          op.package = singleton;
          mid.package = middle;
        };
        instances.a.mc.package = midConsumer;
        instances.b.mc.package = midConsumer;
      }
    ])
    || throw "a singleton demanded through mid from two namespaces evaluated";

  # Declaring op once answers mid's demand in every namespace.
  singleton-auto-transitive-declared-builds =
    let
      ms = manifests (mkCluster [
        {
          availablePackages = {
            op.package = singleton;
            mid.package = middle;
          };
          instances.ops.op.package = singleton;
          instances.a.mc.package = midConsumer;
          instances.b.mc.package = midConsumer;
        }
      ]);
    in
    opNamespaces ms == [ "ops" ]
    || throw "transitive declared op placed in ${builtins.toJSON (opNamespaces ms)}";

  # ops/myop replaces its default aliases, so it does not answer `op` and
  # the consumer's demand places a/op beside it. ops/myop's
  # onePerCluster refuses the cluster.
  singleton-auto-declared-instance-not-answering-fails =
    fails (mkCluster [
      (catalogWith singleton)
      {
        instances.ops.myop = {
          package = singleton;
          aliases = [ "other" ];
        };
        instances.a.consumer.package = consumer;
      }
    ])
    || throw "a second op beside a declared instance that does not answer `op` evaluated";

  # Two declared instances answer `op` in other namespaces, so the consumer
  # in c has more than one to bind to and resolution refuses it.
  singleton-auto-two-declared-instances-elsewhere-fail =
    fails (mkCluster [
      {
        instances.x.op.package = plain;
        instances.y.op.package = plain;
        instances.c.consumer.package = consumer;
      }
    ])
    || throw "a consumer with two candidate instances in other namespaces evaluated";

  # A package that still sets the removed `meta.conflictsWith` gets the error
  # that names it, also when Kix adds the instance.
  singleton-auto-names-the-removed-key =
    let
      old = mkCmPackage {
        name = "op";
        metaExtra = {
          defaultAliases = [ "op" ];
          conflictsWith = [ "cluster:op" ];
        };
        out.who = "op";
      };
      failed =
        (mkClusterCaught [
          (catalogWith old)
          { instances.a.consumer.package = consumer; }
        ]).diagnostics.failedAssertions;
    in
    builtins.any (a: (a.id or null) == "K8891") failed
    || throw "conflictsWith on an added instance: ${builtins.toJSON failed}";

  # With autoNamespace, two singletons demanded from two namespaces are
  # each placed once, in that namespace.
  singleton-auto-two-singletons-auto-namespace =
    let
      op2 = mkCmPackage {
        name = "op2";
        metaExtra = {
          defaultAliases = [ "op2" ];
          onePerCluster = "Two would change the same objects.";
        };
      };
      both = {
        meta.version = "test";
        build =
          {
            self,
            scope,
            op,
            op2,
            ...
          }:
          {
            cm = scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "both";
            };
            root = self.cm;
          };
      };
      ms = manifests (mkCluster [
        {
          availablePackages = {
            op.package = singleton;
            op2.package = op2;
          };
          autoNamespace = "ops";
          instances.a.both.package = both;
          instances.b.both.package = both;
        }
      ]);
      op2Namespaces = map (m: m.metadata.namespace) (
        builtins.filter (m: m.metadata.name == "op2") (ofKind "ConfigMap" ms)
      );
    in
    (opNamespaces ms == [ "ops" ] && op2Namespaces == [ "ops" ])
    || throw "expected op and op2 once in ops, got ${builtins.toJSON (opNamespaces ms)} and ${builtins.toJSON op2Namespaces}";

  # A second consumer bound to the auto-added instance in a does not make
  # the placement safe: removing a/consumer would still remove op, so the
  # cluster is refused.
  singleton-auto-bound-consumer-refused =
    fails (mkCluster [
      (catalogWith singleton)
      (
        { ref, ... }:
        {
          instances.a.consumer.package = consumer;
          instances.b.consumer = {
            package = consumer;
            deps.op = ref.a.op;
          };
        }
      )
    ])
    || throw "a consumer bound to a singleton auto-added beside another consumer evaluated";

  # One declared instance answers consumers in every namespace.
  singleton-auto-declared-instance-serves-every-namespace =
    let
      ms = manifests (mkCluster [
        (catalogWith singleton)
        {
          instances.ops.op.package = singleton;
          instances.a.consumer.package = consumer;
          instances.b.consumer.package = consumer;
        }
      ]);
    in
    (opNamespaces ms == [ "ops" ] && whoIn "a" ms == "ops/op" && whoIn "b" ms == "ops/op")
    || throw "declared singleton not shared: ${builtins.toJSON (opNamespaces ms)}";

  # A catalog entry with a fixed namespace places the singleton once whoever
  # demands it.
  singleton-auto-fixed-catalog-namespace-builds =
    let
      ms = manifests (mkCluster [
        {
          availablePackages.op = {
            package = singleton;
            namespace = "ops";
          };
          instances.a.consumer.package = consumer;
          instances.b.consumer.package = consumer;
        }
      ]);
    in
    (opNamespaces ms == [ "ops" ] && whoIn "a" ms == "ops/op" && whoIn "b" ms == "ops/op")
    || throw "fixed-namespace singleton placed in ${builtins.toJSON (opNamespaces ms)}";

  # Each namespace's optional instance answers its own consumer, even though
  # the catalog entry for `op` runs once per cluster; the catalog is not used.
  singleton-auto-optional-per-namespace-selection =
    let
      ms = manifests (mkCluster [
        (catalogWith singleton)
        {
          instances.a.op = {
            package = plain;
            optional = true;
          };
          instances.b.op = {
            package = plain;
            optional = true;
          };
          instances.a.consumer.package = consumer;
          instances.b.consumer.package = consumer;
        }
      ]);
    in
    (whoIn "a" ms == "a/op" && whoIn "b" ms == "b/op")
    || throw "optional selection: a sees ${whoIn "a" ms}, b sees ${whoIn "b" ms}";

  # Without the marker, each namespace gets its own copy.
  singleton-auto-plain-package-placed-per-namespace =
    let
      ms = manifests (mkCluster [
        (catalogWith plain)
        {
          instances.a.consumer.package = consumer;
          instances.b.consumer.package = consumer;
        }
      ]);
    in
    opNamespaces ms == [
      "a"
      "b"
    ]
    || throw "plain catalog package placed in ${builtins.toJSON (opNamespaces ms)}";

  # One instance of a CRD owner evaluates without onePerCluster;
  # two in different namespaces render the same CRD and fail.
  singleton-auto-shared-crd-fails =
    let
      owner = mkCrdOwner { };
    in
    (
      !(fails (mkCluster [ { instances.ops.op.package = owner; } ]))
      && fails (mkCluster [
        {
          instances.ops.op.package = owner;
          instances.ops2.op.package = owner;
        }
      ])
    )
    || throw "two instances rendering the same CRD evaluated, or one failed";

  # The same holds when auto-instantiation places a plain CRD owner once per
  # requesting namespace.
  singleton-auto-shared-crd-from-auto-instantiation-fails =
    fails (mkCluster [
      (catalogWith (mkCrdOwner { }))
      {
        instances.a.consumer.package = mkConsumer "consumer";
        instances.b.consumer.package = mkConsumer "consumer";
      }
    ])
    || throw "two auto-instantiated copies of a CRD owner evaluated";

  # Two instances that render identical ClusterRoles of the same name fail
  # too. Differing content would also fail the duplicate-resource check;
  # identical content would otherwise be deduplicated into one object.
  singleton-auto-shared-cluster-role-fails =
    let
      roleOwner = {
        meta.version = "test";
        build =
          { self, scope, ... }:
          {
            role = scope.mkClusterResource {
              apiVersion = "rbac.authorization.k8s.io/v1";
              kind = "ClusterRole";
              name = "shared";
              extra.rules = [
                {
                  apiGroups = [ "" ];
                  resources = [ "pods" ];
                  verbs = [ "get" ];
                }
              ];
            };
            root = self.role;
          };
      };
    in
    fails (mkCluster [
      {
        instances.a.r.package = roleOwner;
        instances.b.r.package = roleOwner;
      }
    ])
    || throw "two instances rendering an identical ClusterRole shared evaluated";
}
