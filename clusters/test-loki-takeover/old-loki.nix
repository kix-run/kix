# clusters/test-loki-takeover/old-loki.nix: Loki 3.5.12 as one process on
# emptyDirs, writing to an `s3Bucket` with tenants on or off
# (`auth_enabled = tenants`), as a Loki that Kix did not deploy writes a
# bucket. common.nix uses it.
#
# Its config is what a Helm-installed single-binary Loki of that release
# holds for storage: `common.storage.s3` from the bucket's `out`, the key
# from AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY, and the schema it is
# given. Retention is off. The pod stops with `flush_on_shutdown`, so a
# deploy that removes it flushes its chunks and uploads its index first.

{ schema, tenants }:

{ scope, kix, ... }:
{
  meta = {
    version = "3.5.12";
    description = "Loki 3.5.12 writing a bucket, for the takeover kind run";
    owner = "platform";
  };
  build =
    { self, s3Bucket, ... }:
    let
      image = "docker.io/grafana/loki:3.5.12@sha256:c2a6860c2f94ecc98fffce7c10e6c8b350cf25e2ea3daa255dff27d7c6a4dffc";
      credentials = s3Bucket.out.credentials;
    in
    {
      configMap = scope.mkResource {
        apiVersion = "v1";
        kind = "ConfigMap";
        name = "${scope.instanceName}-config";
        data."config.yaml" = builtins.toJSON {
          auth_enabled = tenants;
          server = {
            http_listen_port = 3100;
            grpc_listen_port = 9095;
          };
          common = {
            instance_addr = "127.0.0.1";
            path_prefix = "/var/loki";
            replication_factor = 1;
            ring.kvstore.store = "inmemory";
            storage.s3 = {
              endpoint = s3Bucket.out.url;
              bucketnames = s3Bucket.out.bucket;
              inherit (s3Bucket.out) region;
              s3forcepathstyle = s3Bucket.out.pathStyle or false;
            };
          };
          schema_config.configs = schema;
          ingester.wal.flush_on_shutdown = true;
          compactor.delete_request_store = "s3";
          analytics.reporting_enabled = false;
        };
      };
      deployment = scope.mkDeployment {
        name = scope.instanceName;
        availability.max = "none";
        spec = {
          replicas = 1;
          strategy.type = "Recreate";
          selector.matchLabels = scope.selectorLabels;
          template = {
            metadata.annotations."checksum/config" = self.configMap.out.contentHash;
            spec = {
              terminationGracePeriodSeconds = 120;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 10001;
                runAsGroup = 10001;
                fsGroup = 10001;
              };
              containers = [
                {
                  name = "loki";
                  inherit image;
                  args = [ "-config.file=/etc/loki/config.yaml" ];
                  env = kix.mkEnvVars {
                    AWS_ACCESS_KEY_ID = credentials.out.keyRef "accessKeyId";
                    AWS_SECRET_ACCESS_KEY = credentials.out.keyRef "secretAccessKey";
                  };
                  ports = [ (kix.port "http" 3100) ];
                  readinessProbe.httpGet = {
                    path = "/ready";
                    port = "http";
                  };
                  livenessProbe.tcpSocket.port = "http";
                  resources = {
                    requests = {
                      cpu = "100m";
                      memory = "256Mi";
                    };
                    limits = {
                      cpu = "1";
                      memory = "1Gi";
                    };
                  };
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    readOnlyRootFilesystem = true;
                    capabilities.drop = [ "ALL" ];
                  };
                  volumeMounts = [
                    {
                      name = "config";
                      mountPath = "/etc/loki";
                    }
                    {
                      name = "data";
                      mountPath = "/var/loki";
                    }
                    {
                      name = "tmp";
                      mountPath = "/tmp";
                    }
                  ];
                }
              ];
              volumes = [
                {
                  name = "config";
                  configMap.name = self.configMap.out.name;
                }
                {
                  name = "data";
                  emptyDir = { };
                }
                {
                  name = "tmp";
                  emptyDir = { };
                }
              ];
            };
          };
        };
      };
      service =
        self.deployment |> kix.service.fromWorkload { name = scope.instanceName; } |> scope.mkResource;
      root = self.service;
    };
}
