# clusters/test-loki-bucket.nix: Loki with its chunks and index in a Garage
# bucket, under default-deny network policy.
#
# One Garage pod (`replicas = 1`) in `storage`, and in `logs` a
# garage-bucket instance with a key from the SOPS file test-garage.nix uses,
# a 1Gi claim, and Loki wired to both. `bucketFrom` is in the past, as for a
# new instance, so today's logs go to the bucket; the filesystem period
# before it stays in the schema and holds nothing. Two retention.streams
# entries keep audit streams for a year and debug streams for a day.
#
# What the kind run checks: push a line, call `POST /flush`, wait for the
# index upload, delete the Loki pod and its claim, deploy again, and read
# the line back. Only the bucket holds it then.
#
# Build:   kix build loki-bucket
# Kind:    scripts/kind-for-test.sh loki-bucket
#
{ kix, packages }:

let
  approvals = import ./approvals.nix;
in

kix.buildCluster {
  name = "test-loki-bucket";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind

    (
      { ref, ... }:
      {
        # kind created with the default CNI disabled; Cilium fills the cni
        # role and enforces the policies Kix derives, so Loki reaches Garage
        # only through the policy derived from the bucket's URL.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        networkPolicy.enable = true;

        instances.kube-system.cilium.package = packages.experimental.cilium;

        # The rpc secret and admin token below are test values only.
        instances.storage = {
          garage = {
            package = packages.experimental.garage;
            config = {
              replicas = 1;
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

        instances.logs = {
          storage = {
            package = packages.persistent-volume-claim;
            config.size = "1Gi";
          };
          loki-bucket = {
            package = packages.experimental.garage-bucket;
            deps.accessKey = ref.logs.loki-bucket-key;
          };
          loki-bucket-key = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/garage-uploads-key.sops.yaml;
              keys = [
                "accessKeyId"
                "secretAccessKey"
              ];
            };
          };
          loki = {
            package = packages.experimental.loki;
            deps.s3Bucket = ref.logs.loki-bucket;
            config = {
              bucketFrom = "2026-01-01";
              retention = {
                period = "168h";
                streams = [
                  {
                    selector = ''{job="k8s-audit"}'';
                    period = "8760h";
                    priority = 1;
                  }
                  {
                    selector = ''{level="debug"}'';
                    period = "24h";
                  }
                ];
              };
            };
          };
        };
      }
    )
  ];
}
