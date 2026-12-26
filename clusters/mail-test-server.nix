# clusters/mail-test-server.nix: an in-cluster mail server for test clusters.
# Mailpit accepts every message and any login on SMTP port 1025, sends nothing
# on, and shows the messages on HTTP port 8025 (`GET /api/v1/messages`).
#
# The instance answers the `smtp` alias (kix.contracts.smtp). The login comes
# from a `mailLogin` dependency with the keys `username` and `password`, in
# the same namespace as the application.
#
#   mail.package = import ./mail-test-server.nix;

{ scope, kix, ... }:
{
  meta = {
    version = "v1.35.1";
    description = "Mailpit, a mail server for tests";
    owner = "platform";
    defaultAliases = [ "smtp" ];
  };
  build =
    { self, mailLogin, ... }:
    {
      deployment =
        {
          name = scope.instanceName;
          availability.max = "none";
          spec = {
            replicas = 1;
            selector.matchLabels = scope.selectorLabels;
            template.spec = {
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 1000;
              };
              containers = [
                {
                  name = "mailpit";
                  image = "docker.io/axllent/mailpit:v1.35.1@sha256:1f1a10999bb1ff72519f4d2693b1e08d878dd90f3beeb6abb5ecf1889f960721";
                  env = kix.mkEnvVars {
                    MP_SMTP_AUTH_ACCEPT_ANY = "true";
                    MP_SMTP_AUTH_ALLOW_INSECURE = "true";
                  };
                  ports = [
                    (kix.port "smtp" 1025)
                    (kix.port "http" 8025)
                  ];
                  readinessProbe.tcpSocket.port = "smtp";
                  livenessProbe.tcpSocket.port = "smtp";
                  securityContext.readOnlyRootFilesystem = true;
                  resources = {
                    requests = {
                      cpu = "20m";
                      memory = "32Mi";
                    };
                    limits = {
                      cpu = "200m";
                      memory = "128Mi";
                    };
                  };
                }
              ];
            };
          };
        }
        |> kix.withMounts [
          (kix.mount.emptyDir {
            name = "tmp";
            mountPath = "/tmp";
            sizeLimit = "64Mi";
          })
        ]
        |> scope.mkDeployment;
      service =
        self.deployment
        |> kix.service.fromWorkload {
          name = scope.instanceName;
          outputs.port = "1025";
        }
        |> scope.mkResource;
      root = {
        resource = self.service;
        out = {
          host = self.service.out.fqdn;
          port = "1025";
          tls = "none";
          external = false;
          from = "noreply@example.org";
          credentials = mailLogin;
        };
      };
    };
}
