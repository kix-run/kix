# filebrowser: the File Browser web file manager, serving the files on one
# volume.
#
# Installs a Deployment and a Service on port 80, and a route through
# `kix.expose` when the cluster has an ingress controller or a gateway.
#
# Dependencies:
#   storage (required)   a claim, mounted at /data. File Browser serves
#                        /data/files and keeps its user database in
#                        /data/database, so users survive restarts.
#   filebrowserUsers (optional)
#                        a secret whose keys are the names in `users` and
#                        whose values are their passwords, at least 12
#                        characters. A `secret` (SOPS source) restarts the
#                        pod when it changes.
#   an ingress controller or gateway, a cluster issuer (optional): read by
#                        `kix.expose` for the route and its TLS
#
# Minimal instance:
#
#   instances.files = {
#     storage = {
#       package = packages.persistent-volume-claim;
#       config.size = "10Gi";
#     };
#     filebrowser.package = packages.experimental.filebrowser;   # takes deps.storage
#   };
#
# Users: with `users` set, the sync-users init container creates or
# updates each listed user on every start: password from
# filebrowserUsers, `scope` (a folder under /data/files, created if
# missing), and permissions. Command execution is off for every user.
# Users removed from `users` stay in the database until deleted in the
# UI. Without `users`, File Browser creates an `admin` user with a random
# password on first start and prints it in the log.
#
#   instances.files.filebrowser = {
#     package = packages.experimental.filebrowser;
#     config.users = {
#       me.admin = true;
#       guest = {
#         scope = "/from-guest";
#         perm.share = false;
#       };
#     };
#   };
#   instances.files.filebrowser-users = {
#     package = packages.secret;
#     aliases = [ "filebrowserUsers" ];
#     config = {
#       source = ./secrets/filebrowser-users.yaml;
#       keys = [ "me" "guest" ];
#     };
#   };
#
# `out`: the Service's `name`, `fqdn`, and `port` (80), and `version`, the File
# Browser version `image.tag` names.
#
# Escape hatches: `ingress` for the route's host and annotations, and the
# instance's `partsOverlays`.
#
# Upgrades: File Browser 2.63.23 opens the database that 2.63.18 wrote. Upstream
# keeps the database format at version 2, and the image's user, port, health
# path, and init script are unchanged. Upgrading from 2.63.18 to 2.63.23 needs
# no steps. To go back, deploy the older package over the newer one: 2.63.18
# reads the database and the files that 2.63.23 wrote. Upstream says nothing
# about which versions upgrade directly to which, or about going back.
#
# Upstream is winding down. The repository is archived on 2026-09-01, and
# 2.63.23 is its last planned release. Upstream fixes no security issues after
# that date.
#
# Limits: one replica, because the database is a single file.

{
  scope,
  lib,
  kix,
}:

let
  release = "v2.63.23";
  name = scope.instanceName;
in
{
  meta = {
    version = release;
    description = "Filebrowser: web-based file manager";
    owner = "app-team";
  };

  options = {
    image = kix.options.image {
      repository = "docker.io/filebrowser/filebrowser";
      tag = release;
      digest = "sha256:a469ea076d4a1b4b1d86a41d130f2f536cd9da996a2b1fb39c0d7635f9d89b9a";
      pullPolicy = null;
    };
    # Upstream publishes no chart or resource guidance. An idle instance
    # holds about 15 MiB. The limit is for previews: File Browser decodes
    # whole photos, two at a time (FB_IMAGE_PROCESSORS below), and eight
    # upright 48-megapixel photos took up to 771 MiB.
    resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "64Mi";
      };
      limits = {
        cpu = "500m";
        memory = "1Gi";
      };
    };
    ingress = kix.options.ingress;
    users = lib.mkOption {
      default = { };
      description = "Users the sync-users init container creates or updates on every start. Each name is also a key of the filebrowserUsers secret, which holds its password.";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            scope = lib.mkOption {
              type = lib.types.str;
              default = "/";
              description = "The user's root folder, relative to /data/files. The init container creates it.";
            };
            admin = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "File Browser's admin permission: manage users and settings.";
            };
            perm = lib.genAttrs [ "create" "delete" "download" "modify" "rename" "share" ] (
              p:
              lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "File Browser's ${p} permission inside the user's scope.";
              }
            );
          };
        }
      );
    };
    tokenExpirationTime = lib.mkOption {
      type = lib.types.str;
      default = "2h";
      description = "How long a login session lasts, as a Go duration. An upload still running when the session expires fails, so raise it for large files over slow links.";
    };
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        storage,
        filebrowserUsers ? null,
        scope,
        kix,
        ...
      }:
      let
        userNames = builtins.attrNames config.users;
        usersSecret = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "filebrowserUsers";
          dep =
            if userNames != [ ] && filebrowserUsers == null then
              scope.fail {
                option = "users";
                message = "`users` lists ${lib.concatStringsSep ", " userNames}, and their passwords come from deps.filebrowserUsers, which is not wired.";
                fix = "Add a secret instance with alias filebrowserUsers and one key per user.";
              }
            else
              filebrowserUsers;
          keys = userNames;
        };

        # The image's settings.json sets database and root; FB_* variables
        # take precedence over the config file.
        fbEnv = [
          {
            name = "FB_DATABASE";
            value = "/data/database/filebrowser.db";
          }
          {
            name = "FB_ROOT";
            value = "/data/files";
          }
          {
            name = "FB_TOKEN_EXPIRATION_TIME";
            value = config.tokenExpirationTime;
          }
          # How many photos it decodes at a time. With its default of 4, it
          # ran out of 1Gi.
          {
            name = "FB_IMAGE_PROCESSORS";
            value = "2";
          }
        ];

        securityContext = {
          runAsNonRoot = true;
          runAsUser = 1000;
          runAsGroup = 1000;
          readOnlyRootFilesystem = true;
        };

        passwordVar = i: "USER_PASSWORD_${toString i}";
        flag = n: v: "--${n}=${lib.boolToString v}";
        userFlags =
          u:
          lib.escapeShellArgs (
            [
              "--scope=${u.scope}"
              (flag "perm.admin" u.admin)
              (flag "perm.execute" false)
            ]
            ++ lib.mapAttrsToList (p: v: flag "perm.${p}" v) u.perm
          );
        syncUser =
          i: n:
          let
            u = config.users.${n};
            arg = lib.escapeShellArg n;
            password = "\"$" + passwordVar i + "\"";
          in
          ''
            mkdir -p /data/files/${lib.escapeShellArg (lib.removePrefix "/" u.scope)}
            if filebrowser users find ${arg} >/dev/null 2>&1; then
              filebrowser users update ${arg} --password=${password} ${userFlags u}
            else
              filebrowser users add ${arg} ${password} ${userFlags u}
            fi
          '';

        # `config init` writes the settings File Browser reads from its
        # database. The server takes its port, address and root from the
        # image's settings.json and the FB_* variables, but `users add`
        # resolves a scope against the root stored in the database, so
        # `config set` writes it there too.
        syncUsersContainer = {
          name = "sync-users";
          image = kix.image.ref config.image;
          inherit securityContext;
          resources = config.resources;
          env =
            fbEnv
            ++ kix.mkEnvVars (
              lib.listToAttrs (
                lib.imap0 (i: n: lib.nameValuePair (passwordVar i) (usersSecret.out.keyRef n)) userNames
              )
            );
          command = [
            "sh"
            "-ec"
            (
              ''
                mkdir -p /data/files /data/database
                if [ ! -f "$FB_DATABASE" ]; then
                  filebrowser config init
                fi
                filebrowser config set --disableExec --root="$FB_ROOT"
              ''
              + lib.concatStrings (lib.imap0 syncUser userNames)
            )
          ];
          volumeMounts = [
            {
              name = storage.out.name;
              mountPath = "/data";
            }
            {
              name = "tmp";
              mountPath = "/tmp";
            }
          ];
        }
        // lib.optionalAttrs (config.image.pullPolicy != null) {
          imagePullPolicy = config.image.pullPolicy;
        };

        # File Browser answers 404 until its root folder exists.
        createRootContainer = removeAttrs syncUsersContainer [ "env" ] // {
          name = "create-root";
          command = [
            "mkdir"
            "-p"
            "/data/files"
          ];
        };
      in
      {
        deployment =
          {
            name = name;
            spec = {
              replicas = 1;
              template.spec.automountServiceAccountToken = false;
              # The database is a bolt file that one process locks; a
              # rolling update's second pod times out waiting for it.
              strategy.type = "Recreate";
              selector.matchLabels = scope.selectorLabels;
              # Kubernetes default: filebrowser documents no shutdown drain.
              template.spec.terminationGracePeriodSeconds = 30;
              # A new volume's top folder can belong to root.
              template.spec.securityContext = {
                fsGroup = 1000;
                fsGroupChangePolicy = "OnRootMismatch";
              };
              template.spec.initContainers = [
                (if userNames != [ ] then syncUsersContainer else createRootContainer)
              ];
              template.spec.containers = [
                (
                  {
                    name = "filebrowser";
                    image = kix.image.ref config.image;
                    # The image's own user is uid 1000; stated so the kubelet
                    # can verify it rather than trust the image.
                    inherit securityContext;
                    env = fbEnv;
                    resources = config.resources;
                    ports = [
                      {
                        name = "http";
                        containerPort = 80;
                        protocol = "TCP";
                      }
                    ];
                    livenessProbe = {
                      httpGet = {
                        path = "/health";
                        port = "http";
                      };
                      periodSeconds = 30;
                    };
                    readinessProbe = {
                      httpGet = {
                        path = "/health";
                        port = "http";
                      };
                    };
                  }
                  // lib.optionalAttrs (config.image.pullPolicy != null) {
                    imagePullPolicy = config.image.pullPolicy;
                  }
                )
              ];
            };
          }
          |> kix.withMounts [
            (kix.mount.pvc storage { mountPath = "/data"; })
            # The image's /init.sh copies settings.json into /config on
            # start.
            (kix.mount.emptyDir {
              name = "config";
              mountPath = "/config";
            })
            (kix.mount.emptyDir {
              name = "tmp";
              mountPath = "/tmp";
            })
          ]
          |> scope.mkDeployment;

        service = self.deployment |> kix.service.fromWorkload { inherit name; } |> scope.mkResource;

        root = {
          resource = self.service;
          out.version = kix.image.version config.image;
        };
      }
    )
    (kix.expose {
      service = "service";
      # Uploads arrive in parts of 10 MB, and ingress-nginx accepts 1 MB.
      defaultAnnotations."nginx.ingress.kubernetes.io/proxy-body-size" = "0";
      # A download can take longer than Envoy's default of 15 seconds.
      timeouts.request = "0s";
    })
  ];
}
