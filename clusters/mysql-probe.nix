# clusters/mysql-probe.nix: a Job that uses a `mysqlDatabase` dependency
# through the real path, for test clusters. It connects with the credentials
# it was given, writes a row and reads it back, checks the character set, and
# checks that it can read neither another database nor the user table. With
# `tls = true` it also checks that the connection uses TLS.
#
#   probe.package = import ./mysql-probe.nix { };

{
  tls ? false,
}:

{
  scope,
  kix,
  ...
}:
{
  meta = {
    description = "Job that reads and writes a MySQL-protocol database through its mysqlDatabase dependency";
    owner = "app-team";
  };
  deps.mysqlDatabase = kix.contracts.experimental.mysqlDatabase.helpers.accept {
    mariadb.minVersion = "10.6";
  };
  build =
    { self, mysqlDatabase, ... }:
    let
      out = mysqlDatabase.out;
      script = ''
        set -eu
        q() { mariadb --host="$DB_HOST" --port="$DB_PORT" --user="$DB_USER" ${
          if tls then "--ssl --disable-ssl-verify-server-cert" else "--skip-ssl"
        } --batch --skip-column-names "$@"; }
        q "$DB_NAME" -e "CREATE TABLE IF NOT EXISTS kix_probe (id BIGINT AUTO_INCREMENT PRIMARY KEY, v VARCHAR(64))"
        value="kix-$(date +%s)-$RANDOM"
        q "$DB_NAME" -e "INSERT INTO kix_probe (v) VALUES ('$value')"
        test "$(q "$DB_NAME" -e "SELECT COUNT(*) FROM kix_probe WHERE v = '$value'")" = 1
        test "$(q "$DB_NAME" -e "SELECT @@character_set_database")" = utf8mb4
        if q mysql -e "SELECT user FROM global_priv" 2> /tmp/err.txt; then
          echo "the application user can read the user table" >&2
          exit 1
        fi
        grep -i denied /tmp/err.txt
        echo "write and read succeeded, and the user table was refused"
      '';
    in
    {
      job =
        {
          name = "${scope.instanceName}-probe";
          labels = scope.selectorLabels;
          spec = {
            backoffLimit = 4;
            template.metadata.labels = scope.selectorLabels;
            template.spec = {
              restartPolicy = "Never";
              automountServiceAccountToken = false;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 999;
                runAsGroup = 999;
                seccompProfile.type = "RuntimeDefault";
              };
              containers = [
                {
                  name = "probe";
                  image = "docker.io/library/mariadb:12.3.4@sha256:b34e1f2b9d369e43e98f3345357ad009bbbe05ccba97c83f1ee616b6f614d021";
                  command = [
                    "/bin/bash"
                    "-c"
                    script
                  ];
                  env = kix.mkEnvVars {
                    DB_HOST = out.host;
                    DB_PORT = out.port;
                    DB_NAME = out.database;
                    DB_USER = out.credentials.out.keyRef "username";
                    MYSQL_PWD = out.credentials.out.keyRef "password";
                  };
                  resources = {
                    requests = {
                      cpu = "50m";
                      memory = "64Mi";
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
        |> kix.withMounts [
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
