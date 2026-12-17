# clusters/test-garage.nix: the Garage object store on kind, with buckets
# for consumers in other namespaces.
#
# Three Garage pods on three workers with replication factor 3, the layout
# Job, and two buckets: one whose key comes from a SOPS file and expires its
# objects, one whose key the site delivers (a secret-ref) and is read-only.
# A probe Job beside each bucket (./s3-bucket-probe.nix) makes real S3
# requests with the bucket's key: the first writes and reads an object, the
# second checks that its key may read and not write.
#
# The three kind workers carry the zone labels a, b, and c
# (test-garage.kind.json), so the layout Job's zones are real zone labels.
#
# prometheus-operator gives Garage its scrape and its alert rules;
# test-garage.rules-test.yaml beside this file tests the rules.
#
# Build:   kix build garage
# Kind:    scripts/kind-for-test.sh garage
#
{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "test-garage";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind

    (
      { ref, ... }:
      {
        # kind created with the default CNI disabled and several workers
        # (see the header); Cilium fills the cni role and enforces the
        # policies Kix derives, so everything below runs under default-deny.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        networkPolicy.enable = true;

        instances.kube-system.cilium = {
          package = packages.experimental.cilium;
        };

        instances.monitoring.prometheus-operator.package = packages.experimental.prometheus-operator;

        # Every rule set, so the package is held to all of them.
        scorecard = {
          enable = true;
          rules = kix.rules;
          # Cilium's findings are not what this cluster tests, so they are
          # `info` here and stay errors everywhere the packages under test
          # run.
          exceptions =
            map
              (rule: {
                inherit rule;
                namespace = "kube-system";
                level = "info";
                reason = "Cilium is not under test in this cluster.";
              })
              [
                "architecture.*"
                "governance.*"
                "reliability.*"
                "security.readOnlyRootfs"
              ];
        };

        instances.storage = {
          garage = {
            package = packages.experimental.garage;
            config = {
              replicas = 3;
              storage.data.size = "2Gi";
            };
          };
          garage-rpc = {
            package = packages.secret;
            aliases = [ "rpcSecret" ];
            config.stringData.secret = "4c6f72656d20697073756d20646f6c6f722073697420616d65742c20636f6e73";
          };
          garage-admin = {
            package = packages.secret;
            aliases = [ "adminToken" ];
            config.stringData.token = "garage-dev-admin-token";
          };
        };

        # Uploads that expire after a week, with a key from a SOPS file.
        instances.apps = {
          uploads = {
            package = packages.experimental.garage-bucket;
            deps.accessKey = ref.apps.uploads-key;
            config.lifecycle = {
              expireAfterDays = 7;
              abortIncompleteUploadsAfterDays = 1;
            };
          };
          # Writes, reads back, lists, and deletes an object with the key.
          uploads-probe = {
            package = import ./s3-bucket-probe.nix { write = true; };
            deps.s3Bucket = ref.apps.uploads;
          };
          uploads-key = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/garage-uploads-key.sops.yaml;
              keys = [
                "accessKeyId"
                "secretAccessKey"
              ];
            };
          };
        };

        # A read-only key the site delivers: the same Secret, with the keys
        # accessKeyId and secretAccessKey, in this namespace and as
        # models-apps-readers-access-key in the storage namespace. The
        # `setup` commands in test-garage.kind.json create both.
        instances.apps-readers = {
          models = {
            package = packages.experimental.garage-bucket;
            config = {
              bucket = "models";
              permissions.write = false;
            };
          };
          # Lists the bucket and expects a write to be refused.
          models-probe = {
            package = import ./s3-bucket-probe.nix { write = false; };
            deps.s3Bucket = ref.apps-readers.models;
          };
          models-key = {
            package = packages.secret-ref;
            aliases = [ "accessKey" ];
            config.keys = [
              "accessKeyId"
              "secretAccessKey"
            ];
          };
        };
      }
    )
  ];
}
