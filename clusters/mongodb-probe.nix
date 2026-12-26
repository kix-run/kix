# clusters/mongodb-probe.nix: a Job that uses a `mongodbDatabase` dependency
# through the real path, for test clusters. It connects with the connection
# string the contract builds, writes a document, reads it back, deletes it,
# adds a validator to the collection, which needs the `dbAdmin` role it asks
# the provider for, and expects a read of the `admin` database to be refused.
#
#   probe.package = import ./mongodb-probe.nix;

{ scope, kix, ... }:
let
  mongodb = kix.contracts.experimental.mongodbDatabase;
  script = ''
    const db = connect(process.env.MONGO_URL);
    const marker = "kix probe " + new Date().toISOString();
    const id = db.kix_probe.insertOne({ marker }, { writeConcern: { w: "majority" } }).insertedId;
    const back = db.kix_probe.findOne({ _id: id });
    if (!back || back.marker !== marker) {
      throw new Error("the document read back is not the one written");
    }
    db.kix_probe.deleteOne({ _id: id });
    print("write, read back, and delete succeeded in " + db.getName());
    db.runCommand({ collMod: "kix_probe", validator: { marker: { $type: "string" } } });
    print("collMod succeeded");
    let refused = false;
    try {
      db.getSiblingDB("admin").system.users.findOne();
    } catch (e) {
      refused = e.codeName === "Unauthorized";
      print("read of admin: " + e.codeName);
    }
    if (!refused) {
      throw new Error("the user could read the admin database");
    }
  '';
in
{
  meta = {
    description = "Job that reads and writes a MongoDB database through its mongodbDatabase dependency";
    owner = "app-team";
  };
  deps.mongodbDatabase = mongodb.helpers.requestRoles [
    "readWrite"
    "dbAdmin"
  ];
  build =
    { self, mongodbDatabase, ... }:
    {
      files = scope.mkResource {
        apiVersion = "v1";
        kind = "ConfigMap";
        name = "${scope.instanceName}-files";
        data."probe.js" = script;
      };
      mongodbCa = mongodb.helpers.caConfigMap {
        inherit scope;
        dep = mongodbDatabase;
      };
      job =
        {
          name = "${scope.instanceName}-probe";
          labels = scope.selectorLabels;
          spec = {
            backoffLimit = 3;
            template.metadata.labels = scope.selectorLabels;
            template.spec = {
              restartPolicy = "Never";
              automountServiceAccountToken = false;
              securityContext = {
                runAsNonRoot = true;
                runAsUser = 1001;
                runAsGroup = 1001;
                fsGroup = 1001;
                seccompProfile.type = "RuntimeDefault";
              };
              containers = [
                {
                  name = "probe";
                  image = "docker.io/percona/percona-server-mongodb:8.0.38-16@sha256:60ec65283ad2108622762910fc964ed4a2617efd05301c691dcb203a04566d97";
                  command = [
                    "mongosh"
                    "--nodb"
                    "--quiet"
                    "--norc"
                    "/probe/probe.js"
                  ];
                  env =
                    mongodbDatabase.out.credentials.out.mkEnv {
                      MONGODB_USERNAME = "username";
                      MONGODB_PASSWORD = "password";
                    }
                    ++ kix.mkEnvVars {
                      HOME = "/home/mongosh";
                      MONGO_URL = mongodb.helpers.connectionString {
                        dep = mongodbDatabase;
                        usernameVar = "MONGODB_USERNAME";
                        passwordVar = "MONGODB_PASSWORD";
                      };
                    };
                  resources = {
                    requests = {
                      cpu = "50m";
                      memory = "128Mi";
                    };
                    limits = {
                      cpu = "1";
                      memory = "512Mi";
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
          (kix.mount.configMap self.files {
            mountPath = "/probe";
            readOnly = true;
          })
          (
            if self.mongodbCa == null then
              null
            else
              kix.mount.configMap self.mongodbCa {
                name = "mongodb-ca";
                mountPath = mongodb.helpers.caDirectory;
                readOnly = true;
              }
          )
          (kix.mount.emptyDir {
            name = "home";
            mountPath = "/home/mongosh";
            sizeLimit = "64Mi";
          })
        ]
        |> scope.mkJob;
      root = self.job;
    };
}
