# clusters/s3-bucket-probe.nix: a Job that uses an `s3Bucket` dependency
# through the real path, for test clusters. It reads the endpoint, bucket,
# region, and key from the dependency's `out`, and runs the AWS CLI against
# it with default settings, path style aside.
#
# With `write = true` it writes an object, reads it back and compares it,
# lists it, and deletes it. With `write = false` it lists the bucket and
# expects a write to be refused with AccessDenied.
#
#   probe.package = import ./s3-bucket-probe.nix { write = true; };

{ write }:

{
  scope,
  kix,
  ...
}:
{
  meta = {
    description = "Job that reads and writes an S3 bucket through its s3Bucket dependency";
    owner = "app-team";
  };
  deps.s3Bucket.assertions = kix.contracts.experimental.s3Bucket.assertions;
  build =
    { self, s3Bucket, ... }:
    let
      out = s3Bucket.out;
      script = ''
        set -eu
        aws configure set default.s3.addressing_style ${if out.pathStyle or false then "path" else "auto"}
        echo "listing s3://$BUCKET at $AWS_ENDPOINT_URL"
        aws s3 ls "s3://$BUCKET/"
      ''
      + (
        if write then
          ''
            echo "kix probe $(date)" > /tmp/probe.txt
            aws s3 cp /tmp/probe.txt "s3://$BUCKET/kix-probe.txt"
            aws s3 cp "s3://$BUCKET/kix-probe.txt" /tmp/back.txt
            cmp /tmp/probe.txt /tmp/back.txt
            aws s3 ls "s3://$BUCKET/" | grep kix-probe.txt
            aws s3 rm "s3://$BUCKET/kix-probe.txt"
            echo "write, read back, list, and delete succeeded"
          ''
        else
          ''
            echo refused > /tmp/probe.txt
            if aws s3 cp /tmp/probe.txt "s3://$BUCKET/kix-probe.txt" 2> /tmp/err.txt; then
              echo "a write succeeded on a read-only key" >&2
              exit 1
            fi
            grep AccessDenied /tmp/err.txt
            echo "read succeeded and the write was refused"
          ''
      );
    in
    {
      job =
        {
          name = "${scope.instanceName}-probe";
          labels = scope.selectorLabels;
          spec = {
            backoffLimit = 2;
            template.metadata.labels = scope.selectorLabels;
            template.spec = {
              restartPolicy = "Never";
              automountServiceAccountToken = false;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 65534;
                runAsGroup = 65534;
                seccompProfile.type = "RuntimeDefault";
              };
              containers = [
                {
                  name = "probe";
                  image = "docker.io/amazon/aws-cli:2.27.50@sha256:48c3d4212e2f5b0e24bdc6af7708f9412ce65425a79575e0f78b8f8c0dcd70ab";
                  command = [
                    "/bin/sh"
                    "-c"
                    script
                  ];
                  env = kix.mkEnvVars {
                    HOME = "/tmp";
                    AWS_ENDPOINT_URL = out.url;
                    AWS_DEFAULT_REGION = out.region;
                    BUCKET = out.bucket;
                    AWS_ACCESS_KEY_ID = out.credentials.out.keyRef "accessKeyId";
                    AWS_SECRET_ACCESS_KEY = out.credentials.out.keyRef "secretAccessKey";
                  };
                  resources = {
                    requests = {
                      cpu = "50m";
                      memory = "128Mi";
                    };
                    limits = {
                      cpu = "500m";
                      memory = "256Mi";
                    };
                  };
                  securityContext = {
                    allowPrivilegeEscalation = false;
                    capabilities.drop = [ "ALL" ];
                    readOnlyRootFilesystem = true;
                  };
                }
              ];
            };
          };
        }
        |> kix.withMountsOn "probe" [
          (kix.mount.emptyDir {
            name = "tmp";
            mountPath = "/tmp";
            sizeLimit = "16Mi";
          })
        ]
        |> scope.mkJob;
      root = self.job;
    };
}
