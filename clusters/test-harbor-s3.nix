# clusters/test-harbor-s3.nix: Harbor with its image layers in an S3
# bucket, on kind under Cilium default-deny.
#
# `store` picks the bucket:
#
#   "garage"   a garage-bucket on a one-pod Garage in namespace `storage`.
#              The registry reaches it through the policy Kix derives from
#              the bucket's URL.
#   "outside"  a versitygw container on kind's Docker network, which
#              Cilium sees as the world, reached through a kix.mkImport. The
#              registry reaches it through the package's own egress policy
#              for the URL's port.
#
# `redirect` turns on redirects to the bucket's own address. Only the
# outside store can take it, because the client reaches that address and
# not the cluster's Service names.
#
#   scripts/kind-for-test.sh harbor-s3
#   docker run -d --name harbor-s3-outside --network kind --ip 172.18.0.250 \
#     -e ROOT_ACCESS_KEY_ID=harbor-outside -e ROOT_SECRET_ACCESS_KEY=harbor-outside-secret \
#     --entrypoint sh <versitygw image> -c 'mkdir -p /tmp/data/harbor /tmp/meta \
#       && exec versitygw --port :7070 posix --sidecar /tmp/meta /tmp/data'
#   kix deploy harbor-s3
#   kubectl -n harbor port-forward svc/harbor-core 8080:80 &
#   crane auth login localhost:8080 -u admin -p Harbor12345 --insecure
#   crane copy --insecure busybox:1.37 localhost:8080/library/s3:1
#
# kind's network is 172.18.0.0/16 unless Docker gave it another one; set
# `outsideUrl` to match.
#
# What the kind run checked, on each store with redirects off and on the
# outside store with them on: an image pushed and pulled; a repository
# deleted and garbage collection run (core.env.GC_TIME_WINDOW_HOURS = "0",
# so new blobs count), after which the bucket held fewer objects and the
# other image still pulled. With the outside store, two registry pods, and
# one force-deleted while it moved the most bytes: during a 1.5 GB upload
# the client got 502 and failed, and the same push then went through the
# other pod; during a download the client got a short body, and a ranged
# request to the other pod finished it with the right digest. With the
# package's egress policy removed, a push to the outside store hung. With
# redirects on, a blob request returned 307 to the outside store, and a
# pull went there. crane refuses a redirect from localhost to a private
# address, so pulls used skopeo. kubectl port-forward exits when a
# forwarded connection breaks, so restart it after each kill.
#
# Switching `store` keeps Harbor's database, which still lists the layers
# in the other store, so push images not pushed before after a switch.
#
# Harbor's public URL is http://localhost:8080, the port-forward, because
# registry clients follow the token realm core hands them.

{ kix, packages }:

let
  approvals = import ./approvals.nix;

  store = "garage";
  redirect = false;
  outsideUrl = "http://172.18.0.250:7070";
in

kix.buildCluster {
  name = "test-harbor-s3";
  modules = [
    (approvals.cilium { })
    kix.flavors.kind

    (
      { ref, ... }:
      {
        networkPolicy.enable = true;

        # kind runs with the default CNI disabled, so the managed cilium
        # instance fills the cni role.
        cluster.roles.cni = {
          binding = "absent";
          provider = null;
        };
        instances.kube-system.cilium.package = packages.experimental.cilium;
        instances.cert-manager.cert-manager.package = packages.experimental.cert-manager;
        instances.cnpg-system.cnpg-operator.package = packages.cnpg-operator;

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

        instances.harbor = {
          harbor = {
            package = packages.harbor;
            deps.s3Bucket = if store == "garage" then ref.harbor.harbor-garage else ref.harbor.harbor-outside;
            config = {
              externalURL = "http://localhost:8080";
              # Two registry pods share the bucket; kind's one node gives
              # availability "none", which defaults to one.
              registry.replicas = 2;
              registry.settings.storage.redirect.disable = !redirect;
              # Garbage collection keeps blobs younger than two hours unless
              # told otherwise; the test deletes them at once.
              core.env.GC_TIME_WINDOW_HOURS = "0";
            };
          };
          # Test values only; they protect nothing. The key was generated
          # for this fixture.
          harbor-secrets = {
            package = packages.secret;
            aliases = [ "harborSecrets" ];
            config.stringData = {
              adminPassword = "Harbor12345";
              secretKey = "0123456789abcdef";
              coreSecret = "dev-core-secret";
              jobserviceSecret = "dev-jobservice-secret";
              csrfKey = "0123456789abcdef0123456789abcdef";
              registryHttpSecret = "dev-registry-http-secret";
              registryPassword = "dev-registry-password";
              tokenPrivateKey = ''
                -----BEGIN RSA PRIVATE KEY-----
                MIIEogIBAAKCAQEAvlnT71GdrFpAHsV+YUh13GO1NdI5mxR0dg/7oF/eCrMmGZht
                8X1oSah39VnfbU6DyxC3LaJbe9IfcnAGIRuPOaCCkUA9C94P2kWkAQFVVwHVhdsE
                +fk/YRjtrlYxvWs56AOo9UPk/iSVLQsss1DHr6gTXFjzBTka78VPzyxNPkEllbNT
                RyXMH0whz5ZY2m3pzYiefZqdzHykYk0TDD4GnhhvOD4V7NKb2+dIWIbV5soexyR3
                kcLh0aVK75mlAnB2CxZZSwBNTE3hpWNOhyWay132G4vUiFrskKUZ9x7YLbdaNHiC
                Ai7+M6B3ro0lUOcCdQpfj2czUHLgvFNeaNHjLwIDAQABAoIBAFrXK5lObdzOxULq
                JUHv/q9KtjQVO4CS5nFhd0g1+BVLIaedYvqYSqi8SWNBnKrhiWvjckfI77fLs049
                v+8U4+kwfJ8s9PUw6IfWLEp+hGedbHUQ7PMOy/xelS9Z2yr2fRAIjx1dZW8Trk1s
                w8xfhKyDnZm4qWGYuw4qL8hC8CoAwl8LbCykYqIQ2a+2Qqk7fKl2XC5SRpKz2Msd
                4oK1kHe2toBopMZa3AdFWMPdSO9iqqzIVOIhDZ6O7s3CNLvhzESfhH2SGLlwrUZ6
                TjS7WRt7VZ8YSvQUNJwR0eSs6katSrtM/+603SRIHtso9R0g5FkqaQx7OqtoaAFo
                WAwCZYECgYEA4O9sQa3SFXlYPyCAAvqgktyEkgnkShfYtg0VvNru4AiVVEco7tkm
                pER21j1yNCwz/v6MUM1loOdbVwq9iEoRmwpf1/AbkKvRAsCpwbqvfiyWhLXr9JtM
                apWCdKxid1a0D+3WiRa18wC1uwt+LrKMxOP8Z3prkc67SrPi967S4vECgYEA2KOt
                KSv34a6qe5QkXJ97TvpKGbTYocjJ8nd5S8a0ZFKYwvEW8ZYt7a+4vK3n94EQbUCy
                EYfostLPKekbm95De6RR+2dYt/Ligi21F3azWs30c9UoF51wIpJ52dppfL0FLXWN
                atwtJuNhGg1ehWqr0YFZYrpJ68YewcriMj1+6B8CgYBrRsTCrju7shu8P6vNv+pF
                IJa5b65JCAZ7DNKJN4Elp/JQN3/2Keqb/WsP0k5dQ5eozY3uG4eUrcKKSL0L+wda
                giAjxIfg/5C3V1ue4YJBEtLWiEz4Y/iV/KgzLOPpNpi54BypVQOB2ZzSkDCl5NHu
                NS1zzJbw+z+n6RMePWqmgQKBgF10vo60WQsSvpjxH36VjixT7QOJ8KpaZEQlJj56
                Sfe9agku2CcAEnAnDhrXKuqq0ttOvYKyjsAWESiTV0W2bIY6LOO3gZ5ZOT3PWf/1
                RQo3Lu2JVvJZCLbhWY+RmVAmesVRoOAoe5H7JTiH6+7CRbzrgBQHKTx9C2eujkX+
                IXEhAoGAVlRV3c29la5iN4W2qtPbU+jQe3nYvTwOe/ISZ+W2UEDVjbMLgfzemdpL
                pzIQIprUYAlTtXS7rirCiePnqzcezXOobi0IUqsqHMp+vq8lazNvwRRPXBDAkb6f
                mrvD/ESbKXlhvyWs5bhDZXs5ivWLOV0cI7R+K9YZCt7Ox1BQ1uc=
                -----END RSA PRIVATE KEY-----
              '';
            };
          };

          harbor-garage = {
            package = packages.experimental.garage-bucket;
            aliases = [ ];
            deps.accessKey = ref.harbor.harbor-garage-key;
            config.bucket = "harbor";
          };
          harbor-garage-key = {
            package = packages.secret;
            config = {
              source = ./dev-secrets/garage-uploads-key.sops.yaml;
              keys = [
                "accessKeyId"
                "secretAccessKey"
              ];
            };
          };

          # The versitygw container outside the cluster (see the top).
          harbor-outside = {
            package = kix.mkImport {
              scope = "namespace";
              out = {
                url = outsideUrl;
                bucket = "harbor";
                region = "us-east-1";
                pathStyle = true;
                credentials = ref.harbor.harbor-outside-key;
              };
            };
            aliases = [ ];
          };
          harbor-outside-key = {
            package = packages.secret;
            config.stringData = {
              accessKeyId = "harbor-outside";
              secretAccessKey = "harbor-outside-secret";
            };
          };

          harbor-valkey-password = {
            package = packages.secret;
            aliases = [ "valkeyPassword" ];
            config.stringData.password = "dev-valkey-password";
          };
          harbor-valkey = {
            package = packages.valkey;
            config.sentinel.enabled = false;
          };
          harbor-pg = {
            package = packages.cnpg-cluster;
            aliases = [ "postgres" ];
            config = {
              instances = 1;
              storage.size = "1Gi";
              resources.requests.cpu = "250m";
            };
          };
          harbor-db = {
            package = packages.experimental.cnpg-database;
            aliases = [ "database" ];
            config = {
              database = "registry";
              user = "harbor";
            };
          };
          harbor-db-password = {
            package = packages.secret;
            aliases = [ "password" ];
            config = {
              source = ./dev-secrets/harbor-db.sops.yaml;
              keys = [ "password" ];
            };
          };
        };
      }
    )
  ];
}
