# Tests for `kix.run/fixed-fields`: the record `kindFacts.fixedFieldsOf`
# makes of the fields Kubernetes does not let change on a live object, one
# test for each kind in the table, and the annotation `mkResource` writes
# from it.

{
  lib,
  k8s,
  kixKeys,
  mkCluster,
  manifests,
  byName,
  ...
}:

let
  inherit (k8s.kindFacts) fixedFieldsOf;

  object =
    apiVersion: kind: rest:
    {
      inherit apiVersion kind;
      metadata.name = "x";
    }
    // rest;

  hashes = manifest: builtins.mapAttrs (_: f: f.hash) (fixedFieldsOf manifest).fields;
  owned = manifest: builtins.mapAttrs (_: f: f.owned) (fixedFieldsOf manifest).fields;
  paths = manifest: builtins.attrNames (fixedFieldsOf manifest).fields;

  # Return the paths whose recorded values differ between two manifests.
  # A path only one of them records is left out, as the deploy leaves it.
  changed =
    a: b:
    let
      ha = hashes a;
      hb = hashes b;
    in
    builtins.filter (p: hb ? ${p} && ha.${p} != hb.${p}) (builtins.attrNames ha);

  check = name: ok: ok || throw "fixed-fields: ${name}";

  service = spec: object "v1" "Service" { inherit spec; };
  workload =
    kind: spec:
    object "apps/v1" kind {
      spec = {
        selector.matchLabels.app = "a";
      }
      // spec;
    };
  priority = rest: object "scheduling.k8s.io/v1" "PriorityClass" ({ value = 10; } // rest);
  binding =
    kind: roleRef:
    object "rbac.authorization.k8s.io/v1" kind {
      inherit roleRef;
      subjects = [ ];
    };
  storageClass =
    rest: object "storage.k8s.io/v1" "StorageClass" ({ provisioner = "p.example"; } // rest);
  claim =
    spec:
    object "v1" "PersistentVolumeClaim" {
      spec = {
        accessModes = [ "ReadWriteOnce" ];
        resources.requests.storage = "1Gi";
      }
      // spec;
    };
  stateful = workload "StatefulSet";
in
{
  # A Service records `spec.clusterIP`. Leaving it out is a value of its
  # own, so a Service that becomes headless or stops being headless counts
  # as changed, and a change to another field does not.
  fixed-fields-service =
    let
      plain = service { ports = [ { port = 80; } ]; };
      headless = service {
        clusterIP = "None";
        ports = [ { port = 80; } ];
      };
    in
    check "service" (
      paths plain == [ "spec.clusterIP" ]
      && changed plain headless == [ "spec.clusterIP" ]
      && changed headless plain == [ "spec.clusterIP" ]
      &&
        changed plain (service {
          ports = [ { port = 81; } ];
        }) == [ ]
      && owned plain == { "spec.clusterIP" = "none"; }
      # Kubernetes reads an empty `clusterIP` as one left out.
      &&
        changed plain (service {
          clusterIP = "";
          ports = [ { port = 80; } ];
        }) == [ ]
      &&
        changed plain (service {
          clusterIP = null;
          ports = [ { port = 80; } ];
        }) == [ ]
    );

  # A value that differs only in nulls, empty lists, and empty sets is the
  # same value to Kubernetes, at any depth, so it records the same hash.
  fixed-fields-absent-parts =
    let
      a = workload "Deployment" { };
      same =
        selector:
        changed a (
          workload "Deployment" {
            inherit selector;
          }
        ) == [ ];
    in
    check "absent parts" (
      same {
        matchLabels.app = "a";
        matchExpressions = [ ];
      }
      && same {
        matchLabels.app = "a";
        matchExpressions = null;
      }
      && same {
        matchLabels = {
          app = "a";
          gone = null;
        };
      }
      &&
        changed (stateful { serviceName = "s"; }) (stateful {
          serviceName = "s";
          volumeClaimTemplates = null;
          podManagementPolicy = null;
        }) == [ ]
      &&
        changed (storageClass { }) (storageClass {
          parameters = null;
        }) == [ ]
    );

  # The hashes are stored on clusters, so a change to how a value is hashed
  # must raise the record's version. These values pin version 1.
  fixed-fields-pinned-hashes = check "pinned hashes" (
    (fixedFieldsOf (service { })).version == 1
    && hashes (service { }) == { "spec.clusterIP" = "74234e98afe7498f"; }
    &&
      hashes (service {
        clusterIP = "None";
      }) == {
        "spec.clusterIP" = "f2953d2931e36d0c";
      }
    && hashes (workload "Deployment" { }) == { "spec.selector" = "03590b33610ebb36"; }
    &&
      hashes (stateful {
        serviceName = "s";
      }) == {
        "spec.podManagementPolicy" = "df461aaf9cc18908";
        "spec.selector" = "03590b33610ebb36";
        "spec.serviceName" = "0f4657778ae14ff7";
        "spec.volumeClaimTemplates" = "74234e98afe7498f";
      }
    &&
      hashes (claim {
        storageClassName = "fast";
      }) == {
        "spec.accessModes" = "2ab3b553c64c5517";
        "spec.selector" = "74234e98afe7498f";
        "spec.storageClassName" = "079c9d12005aad81";
        "spec.volumeMode" = "175be4a7ff15d3ab";
      }
  );

  # A Deployment, a DaemonSet, and a ReplicaSet record their selector, and a
  # replace deletes their pods.
  fixed-fields-selector-workloads = check "selector workloads" (
    builtins.all
      (
        kind:
        let
          a = workload kind { };
          b = workload kind { selector.matchLabels.app = "b"; };
        in
        paths a == [ "spec.selector" ]
        && changed a b == [ "spec.selector" ]
        && changed a (workload kind { replicas = 3; }) == [ ]
        && owned a == { "spec.selector" = "deleted"; }
      )
      [
        "Deployment"
        "DaemonSet"
        "ReplicaSet"
      ]
  );

  # A StatefulSet records four fields. A replace keeps its pods and claims
  # for every one but the selector. Stating a default changes nothing.
  fixed-fields-stateful-set =
    let
      a = stateful { serviceName = "s"; };
    in
    check "stateful set" (
      paths a == [
        "spec.podManagementPolicy"
        "spec.selector"
        "spec.serviceName"
        "spec.volumeClaimTemplates"
      ]
      && (fixedFieldsOf a).fields."spec.volumeClaimTemplates".claimsUnchanged
      && !((fixedFieldsOf a).fields."spec.serviceName" ? claimsUnchanged)
      &&
        owned a == {
          "spec.podManagementPolicy" = "kept";
          "spec.selector" = "deleted";
          "spec.serviceName" = "kept";
          "spec.volumeClaimTemplates" = "kept";
        }
      &&
        changed a (stateful {
          serviceName = "s";
          selector.matchLabels.app = "b";
        }) == [ "spec.selector" ]
      &&
        changed a (stateful {
          serviceName = "t";
        }) == [ "spec.serviceName" ]
      &&
        changed a (stateful {
          serviceName = "s";
          podManagementPolicy = "Parallel";
        }) == [ "spec.podManagementPolicy" ]
      &&
        changed a (stateful {
          serviceName = "s";
          podManagementPolicy = "OrderedReady";
          volumeClaimTemplates = [ ];
        }) == [ ]
      &&
        changed a (stateful {
          serviceName = "s";
          volumeClaimTemplates = [ { metadata.name = "data"; } ];
        }) == [ "spec.volumeClaimTemplates" ]
      &&
        changed a (stateful {
          serviceName = "s";
          replicas = 3;
        }) == [ ]
    );

  # Deleting a StatefulSet deletes its claims only under the retention
  # policy `whenDeleted: Delete`, so only then does the record say that the
  # data goes with the object.
  fixed-fields-stateful-set-loses-data =
    let
      withClaims =
        extra:
        stateful (
          {
            serviceName = "s";
            volumeClaimTemplates = [ { metadata.name = "data"; } ];
          }
          // extra
        );
      loses = manifest: (fixedFieldsOf manifest).losesData or false;
    in
    check "stateful set loses data" (
      !(loses (withClaims { }))
      && !(loses (withClaims {
        persistentVolumeClaimRetentionPolicy.whenDeleted = "Retain";
      }))
      && loses (withClaims {
        persistentVolumeClaimRetentionPolicy.whenDeleted = "Delete";
      })
      && !(loses (stateful {
        serviceName = "s";
        persistentVolumeClaimRetentionPolicy.whenDeleted = "Delete";
      }))
    );

  # A PriorityClass records `value` and `preemptionPolicy`, and stating the
  # default policy changes nothing.
  fixed-fields-priority-class =
    let
      a = priority { };
    in
    check "priority class" (
      paths a == [
        "preemptionPolicy"
        "value"
      ]
      &&
        changed a (priority {
          value = 20;
        }) == [ "value" ]
      &&
        changed a (priority {
          preemptionPolicy = "Never";
        }) == [ "preemptionPolicy" ]
      &&
        changed a (priority {
          preemptionPolicy = "PreemptLowerPriority";
        }) == [ ]
      &&
        changed a (priority {
          description = "d";
        }) == [ ]
    );

  # A record names the held fields the build sets: the node ports of a
  # Service and the default flag of a PriorityClass. A field left out, or a
  # PriorityClass that is not the default, names none, and the held fields
  # are no fixed fields.
  fixed-fields-held =
    let
      held = manifest: (fixedFieldsOf manifest).held or [ ];
      nodePorts = service {
        type = "LoadBalancer";
        ports = [
          { port = 80; }
          {
            port = 443;
            nodePort = 30443;
          }
        ];
        healthCheckNodePort = 30900;
      };
    in
    check "held fields" (
      held nodePorts == [
        "spec.ports.*.nodePort"
        "spec.healthCheckNodePort"
      ]
      && paths nodePorts == [ "spec.clusterIP" ]
      &&
        held (service {
          ports = [ { port = 80; } ];
        }) == [ ]
      && !(
        (fixedFieldsOf (service {
          ports = [ { port = 80; } ];
        })) ? held
      )
      &&
        held (priority {
          globalDefault = true;
        }) == [ "globalDefault" ]
      &&
        held (priority {
          globalDefault = false;
        }) == [ ]
      &&
        changed (priority { }) (priority {
          globalDefault = true;
        }) == [ ]
    );

  # A RoleBinding and a ClusterRoleBinding record the role they name, and
  # stating the default API group changes nothing.
  fixed-fields-role-bindings = check "role bindings" (
    builtins.all
      (
        kind:
        let
          a = binding kind {
            kind = "Role";
            name = "a";
          };
        in
        paths a == [
          "roleRef.apiGroup"
          "roleRef.kind"
          "roleRef.name"
        ]
        &&
          changed a (
            binding kind {
              kind = "Role";
              name = "b";
            }
          ) == [ "roleRef.name" ]
        &&
          changed a (
            binding kind {
              kind = "ClusterRole";
              name = "a";
            }
          ) == [ "roleRef.kind" ]
        &&
          changed a (
            binding kind {
              apiGroup = "rbac.authorization.k8s.io";
              kind = "Role";
              name = "a";
            }
          ) == [ ]
      )
      [
        "RoleBinding"
        "ClusterRoleBinding"
      ]
  );

  # A StorageClass records four fields, with the defaults Kubernetes gives
  # three of them. A change to `allowVolumeExpansion` is made in place.
  fixed-fields-storage-class =
    let
      a = storageClass { };
    in
    check "storage class" (
      paths a == [
        "parameters"
        "provisioner"
        "reclaimPolicy"
        "volumeBindingMode"
      ]
      &&
        changed a (storageClass {
          provisioner = "q.example";
        }) == [ "provisioner" ]
      &&
        changed a (storageClass {
          parameters.type = "fast";
        }) == [ "parameters" ]
      &&
        changed a (storageClass {
          reclaimPolicy = "Retain";
        }) == [ "reclaimPolicy" ]
      &&
        changed a (storageClass {
          volumeBindingMode = "WaitForFirstConsumer";
        }) == [ "volumeBindingMode" ]
      &&
        changed a (storageClass {
          parameters = { };
          reclaimPolicy = "Delete";
          volumeBindingMode = "Immediate";
          allowVolumeExpansion = true;
        }) == [ ]
    );

  # A claim records its storage class only when the manifest states one,
  # because the cluster picks the class otherwise. Adding the field is then
  # no change, a different class is, and a larger request is made in place.
  # Deleting a claim deletes its data.
  fixed-fields-claim =
    let
      a = claim { };
      fast = claim { storageClassName = "fast"; };
    in
    check "claim" (
      paths a == [
        "spec.accessModes"
        "spec.selector"
        "spec.volumeMode"
      ]
      && changed a fast == [ ]
      && changed fast a == [ ]
      &&
        changed fast (claim {
          storageClassName = "slow";
        }) == [ "spec.storageClassName" ]
      &&
        changed a (claim {
          accessModes = [ "ReadWriteMany" ];
        }) == [ "spec.accessModes" ]
      &&
        changed a (claim {
          volumeMode = "Block";
        }) == [ "spec.volumeMode" ]
      &&
        changed a (claim {
          volumeMode = "Filesystem";
        }) == [ ]
      &&
        changed a (claim {
          resources.requests.storage = "2Gi";
        }) == [ ]
      && (fixedFieldsOf a).losesData
    );

  # A kind with no row has no record, and holds no data unless it is a
  # volume.
  fixed-fields-other-kinds = check "other kinds" (
    fixedFieldsOf (object "v1" "ConfigMap" { data.a = "b"; }) == null
    && fixedFieldsOf (object "v1" "PersistentVolume" { }) == null
    && fixedFieldsOf (object "example.com/v1" "Service" { spec.clusterIP = "None"; }) == null
  );

  # `mkResource` writes the record as JSON on an object of a kind with a
  # row, and nothing on any other object.
  fixed-fields-annotation =
    let
      cluster = mkCluster [
        {
          namespaces.app = { };
          instances.app.web.package = {
            meta.version = "test";
            build =
              { self, scope, ... }:
              {
                settings = scope.mkResource {
                  apiVersion = "v1";
                  kind = "ConfigMap";
                  name = "settings";
                  extra.data.a = "b";
                };
                service = scope.mkResource {
                  apiVersion = "v1";
                  kind = "Service";
                  name = "web";
                  spec = {
                    clusterIP = "None";
                    ports = [ { port = 80; } ];
                  };
                };
                root = self.settings;
              };
          };
        }
      ];
      ms = manifests cluster;
      noteOf = name: ((byName name ms).metadata.annotations or { }).${kixKeys.fixedFields} or null;
      record = builtins.fromJSON (noteOf "web");
      field = record.fields."spec.clusterIP";
    in
    check "annotation" (
      noteOf "settings" == null
      && builtins.attrNames record.fields == [ "spec.clusterIP" ]
      && field.owned == "none"
      && record.version == 1
      && builtins.stringLength field.hash == 16
      && !(record ? losesData)
    );
}
