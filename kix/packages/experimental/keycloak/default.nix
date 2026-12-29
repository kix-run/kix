# keycloak: Keycloak, an identity and access management server (OpenID
# Connect, OAuth 2.0, and SAML), with its database on PostgreSQL.
#
# Installs a Deployment, a Service on port 8080, and a route through
# `kix.expose` when the cluster has an ingress controller or a gateway and
# the instance has a host (`ingress.host`, or the cluster's
# `cluster.domain`). Keycloak keeps realms, users, clients, and sessions
# that must survive a restart in the database, so the pods are stateless.
#
# Dependencies:
#   database (required)        a PostgreSQL database and role with
#                              `out.{host,port,database}` and
#                              `out.credentials` (keys `username` and
#                              `password`), such as stackgres-database.
#                              When `out.tls` is true, the package sets
#                              `KC_DB_URL_PROPERTIES` to
#                              `?sslmode=require`. When it is false, null,
#                              or absent, the JDBC driver's default sslmode
#                              `prefer` applies, and `env` may set
#                              `KC_DB_URL_PROPERTIES`.
#   bootstrapAdmin (required)  a secret with keys `username` and
#                              `password`. Keycloak creates this temporary
#                              administrator in the master realm only when
#                              the master realm does not exist yet, on the
#                              first start against an empty database.
#                              Keycloak reads the secret only then, and a
#                              changed secret does not restart the pods or
#                              rotate that administrator; manage
#                              administrators in Keycloak itself.
#   prometheus (optional)      adds the management port to the Service as
#                              `metrics` and a ServiceMonitor. Keycloak
#                              serves metrics on the management port (9000)
#                              while `metrics.enabled` is true, with or
#                              without this dependency, so adding a
#                              Prometheus does not restart Keycloak.
#   ingressNginx or gateway, clusterIssuer (optional)
#                              the route from `kix.expose`.
#   smtp (optional)            a mail server honouring kix.contracts.smtp.
#                              Keycloak keeps mail settings in each realm,
#                              so enter the server, sender, and login in
#                              the realm's Email tab. The dependency opens
#                              egress to the server's port when it is
#                              outside the cluster.
#
# Minimal instances, with a stackgres-cluster `postgres` elsewhere
# (`clusters/test-keycloak.nix` evaluates this shape with `stringData`):
#
#   instances.auth = {
#     keycloak = {
#       package = packages.experimental.keycloak;
#       config.ingress.host = "auth.example.com";
#     };
#     keycloak-db.package = packages.experimental.stackgres-database;
#     keycloak-db-password = {
#       package = packages.secret;
#       aliases = [ "password" ];
#       config = { source = ./secrets/keycloak-db.yaml; keys = [ "password" ]; };
#     };
#     keycloak-admin = {
#       package = packages.secret;
#       aliases = [ "bootstrapAdmin" ];
#       config.source = ./secrets/keycloak-admin.sops.yaml;
#       config.keys = [ "username" "password" ];
#     };
#   };
#
# Public URL: `KC_HOSTNAME` is the route's URL. Keycloak's `start` command
# refuses to run without a hostname, so evaluation fails when Kix derives no
# URL and `env.KC_HOSTNAME` is unset. When TLS terminates outside Kix (for
# example behind cloudflared), set `env.KC_HOSTNAME` to the public URL,
# including the scheme. `KC_PROXY_HEADERS = "xforwarded"` makes Keycloak
# trust the X-Forwarded-* headers of the proxy in front of it. A client that
# reaches port 8080 without that proxy can set those headers itself.
#
# Realms, clients, and users are not managed by this package. Create them in
# the admin console or the admin REST API at `out.url`, logged in as the
# bootstrap administrator, and replace that temporary administrator with a
# permanent one.
#
# Replicas follow the cluster's availability level (one at `none`, two
# above); the instance's `availability` overrides
# it. The pods form one Infinispan cluster through Keycloak's default
# `jdbc-ping` stack: each pod records its address in the database and dials
# its peers on ports 7800 (JGroups) and 57800 (failure detection). Keycloak
# secures that traffic with mutual TLS, from a certificate it generates and
# stores in the database. With more than one replica, the policy
# `<instance>-jgroups` admits both ports between the instance's own pods.
#
# Every rollout stops all pods before starting new ones (`Recreate`).
# Keycloak's update-compatibility guide lists the changes that need every
# old pod stopped first, including a new minor release (its first pod
# migrates the schema) and a changed cache option. Evaluation cannot tell
# which kind of change a deploy carries, so a deploy makes Keycloak
# unavailable until a new pod is ready.
#
# Upgrades: 26.8.4 is a patch release of 26.8. It migrates no realm, and its
# one schema change applies to MySQL and MariaDB only. A database last used
# by 26.8.2 or older still runs `MigrateTo26_8_3`, which writes `secretSize`
# into `aes-generated` key providers and keeps their keys. Keycloak's
# update-compatibility check allows a rolling update from 26.8.3, and the
# package still uses `Recreate`, for the reason above.
#
# Going back to 26.8.3 on an upgraded database starts the pod, and the log
# says "Possibly incorrect state of migration". Realms, users, clients, and
# keys stay as they were, and logins and admin writes work. Upstream supports
# going back only by restoring a database backup, so take one first. A
# deploy that goes back to an older minor release stops with `[K3398]` until
# you pass `--accept-migrations`.
#
# Each instance needs its own database. Two instances on one database share
# realms and the JGroups discovery table, and nothing in the build refuses
# that wiring.
#
# Keycloak runs `start` without `--optimized`: the stock image is built for
# other build-time options (database vendor, health, metrics), so every
# start re-runs Keycloak's build step before it serves. The startup probe
# and the progress deadline allow 15 minutes, which also covers the first
# start's schema creation.
#
# Network policy covers the database, the route, the scrape, the peers,
# and the mail server of the `smtp` dependency. Identity brokering and user
# federation (LDAP) dial servers outside the cluster that differ per
# instance, and the package declares no egress to them. Under default deny,
# add a NetworkPolicy or a CiliumNetworkPolicy that selects this instance's
# pods and allows that egress.
#
# `out`, checked by `kix.contracts.experimental.oidcProvider`:
#   url          the public URL, `KC_HOSTNAME`.
#   issuerUrl    a function from a realm name to that realm's OpenID
#                Connect issuer, `<url>/realms/<realm>`.
#   endpoints    a function from a realm name to `{ authorizationUrl;
#                tokenUrl; userinfoUrl; }`. The authorization URL is
#                public, for the browser. The token and userinfo URLs are
#                the Service's in-cluster address, so an application that
#                dials them gets derived egress to Keycloak. They are plain
#                HTTP (port 8080), so the client secret crosses the pod
#                network unencrypted.
# Applications (grafana, harbor, immich) sign in through an `oidc-client`
# instance in their namespace, which takes this instance as its
# `oidcProvider` dependency with a realm and the client's secret; each
# application's header names the redirect URI to register. The package
# answers no alias by default, because two Keycloak instances answering one
# would fail every such client in the cluster. Wire it with
# `deps.oidcProvider = ref.<ns>.<instance>`, or give the one instance
# `aliases = [ "oidcProvider" ]`.
#
# Alerts: with a prometheus dependency and `metrics.enabled`, a
# PrometheusRule `<instance>-alerts` selects the Service's series.
#   KeycloakDown (critical)                   no replica answers a scrape,
#                                             so no login succeeds.
#   KeycloakDatabasePoolExhausted (warning)   threads on a pod keep waiting
#                                             for a database connection.
# A database outage keeps the management port answering but fails the
# readiness probe, so it shows as KubeDeploymentReplicasMismatch from
# prometheus-default-rules, beside the database's own alerts. Server-error
# and latency objectives (`http_server_requests_seconds`) are left to the
# site. Failed logins need `KC_EVENT_METRICS_USER_ENABLED` in `env`, and
# the site alerts on `keycloak_user_events_total`. Keycloak marks its
# `vendor_jgroups_*` clustering metrics as unfit for alerting, so a split
# cache cluster has no alert.
#
# Themes: `themes.<name>` is a folder in Keycloak's theme layout, with a
# folder per theme type (`login`, `account`, `email`):
#
#   config.themes.example = ./themes/example;
#   # themes/example/login/theme.properties
#   # themes/example/login/resources/css/example.css
#
# The stock image reads it from /opt/keycloak/themes/<name>, so an own look
# needs no image of its own. A realm uses a theme once its `loginTheme` (or
# `accountTheme`, `emailTheme`) names it, set where the realm is managed.
# Deploy the theme first: Keycloak shows its own theme, and logs an error,
# for a name it does not find.
#   - A `.properties` file or a template that Keycloak cannot read answers
#     every sign-in to the realm with an error 500. Evaluation does not read
#     them, so open the sign-in page with a changed theme before a deploy.
#     Giving the realm its old theme back in the admin API helps at once,
#     without a restart. Keep the `master` realm on a built-in theme, so
#     that its administrators can still sign in.
#   - Extend a built-in theme (`parent=keycloak.v2`) and change CSS and
#     messages. A copied template (`.ftl`) misses the fixes a new release
#     makes to the original.
#   - A folder holds text files, 1 MiB per theme. Put a font or a picture into the
#     CSS as a `data:` URL, or use SVG.
#   - A changed theme restarts Keycloak, which reads messages and
#     theme.properties once.
#   - Browsers keep a theme's files for an hour. Keycloak's own default is
#     30 days, under an address that changes only with Keycloak's version,
#     so visitors would keep the old CSS. `env` may set
#     `KC_SPI_THEME__STATIC_MAX_AGE`, in seconds.
#
# A theme over 1 MiB, or one that is released on its own, can come from an
# image, which Kubernetes mounts read-only:
#
#   config.themes.example = {
#     image = {
#       repository = "registry.example.com/keycloak-theme";
#       tag = "1.4.0";
#       digest = "sha256:...";
#     };
#     path = "theme/example"; # the folder that holds login/, account/, email/
#   };
#
#   - It needs Kubernetes 1.35 and containerd 2.1 (or CRI-O 1.31) on the
#     nodes. 1.33 and 1.34 need the `ImageVolume` feature gate.
#   - A pod does not start without the image, and `Recreate` stops the old
#     pods first. So the Job <instance>-theme-check pulls each theme image,
#     and Keycloak's own, and looks for the theme before the Deployment
#     changes. An image that is missing, or a wrong `path`, fails the deploy
#     while the old pods still run. The Job runs on one node: use a registry
#     that every node reaches.
#   - Update the image by editing its tag and digest here in the code. A pin
#     file cannot set it.
#   - A private image needs a pull Secret on both pods, through
#     `partsOverlays` for `deployment` and `themeCheck`, or on the nodes.
#   - An image can also hold a JAR for /opt/keycloak/providers, as Keycloakify
#     makes them. Mount it with `kix.mount.image` and `subPath` in
#     `partsOverlays`. The option does not cover it, since Keycloak runs a
#     JAR's code.
#
# Escape hatches: `env` for Keycloak options (`KC_*`), `extraArgs` for
# options of `kc.sh start`, and the instance's `partsOverlays` for probes,
# resources, and placement.

{
  scope,
  lib,
  kix,
  availability,
}:

let
  release = "26.8.4";
  name = scope.instanceName;

  # Covers the build step that `start` runs on every boot and the first
  # start's schema creation.
  startupSeconds = 900;

  httpPort = 8080;
  managementPort = 9000;
  jgroupsPort = 7800;
  # Keycloak's failure detection listens on the JGroups port plus 50000.
  jgroupsFdPort = 57800;
  jgroupsPorts = [
    jgroupsPort
    jgroupsFdPort
  ];

  # `kc.sh` reads each option from KC_<OPTION> or --<option>, so the flag
  # spellings of the owned variables come from their names.
  flagOf = var: "--" + lib.toLower (lib.replaceStrings [ "_" ] [ "-" ] (lib.removePrefix "KC_" var));

  refuseTheme =
    theme: message: fix:
    scope.fail {
      option = "themes.${theme}";
      inherit message fix;
    };

  # A folder may be a derivation or a flake input, which are sets too.
  isImageTheme = source: builtins.isAttrs source && !(source ? outPath);

  checkThemeName =
    theme: source:
    if builtins.match "[a-z0-9]([-a-z0-9]*[a-z0-9])?" theme == null then
      refuseTheme theme "The theme name '${theme}' is not lowercase letters, digits, and '-'."
        "Rename the theme."
    else if builtins.elem theme builtinThemes then
      refuseTheme theme
        "'${theme}' is a theme of Keycloak's own, and every realm that uses it would change."
        "Give the theme another name, and set parent=${theme} in its theme.properties."
    else
      source;

  # `path` without slashes around it, or null for the whole image.
  imagePath =
    theme: path:
    let
      parts = builtins.filter (part: part != "") (lib.splitString "/" path);
    in
    if builtins.elem ".." parts then
      refuseTheme theme "path '${path}' leaves the image."
        "Give the folder inside the image, without '..'."
    else if parts == [ ] then
      null
    else
      lib.concatStringsSep "/" parts;

  # The ConfigMap of a theme folder: its data, a key per file, and where
  # each key goes. A key cannot have a slash.
  themeFiles =
    theme: dir:
    let
      files = map (f: lib.removePrefix "${toString dir}/" (toString f)) (
        lib.filesystem.listFilesRecursive dir
      );
      items = map (path: {
        inherit path;
        key = lib.replaceStrings [ "/" ] [ "__" ] path;
      }) files;
      data = lib.listToAttrs (
        map (i: lib.nameValuePair i.key (builtins.readFile (dir + "/${i.path}"))) items
      );
      badNames = builtins.filter (f: builtins.match "[-._/a-zA-Z0-9]+" f == null) files;
      size = lib.foldl' (sum: text: sum + builtins.stringLength text) 0 (builtins.attrValues data);
      refuse = refuseTheme theme;
    in
    if !(lib.any (f: builtins.match "[^/]+/theme.properties" f != null) files) then
      refuse "The folder has no <type>/theme.properties, such as login/theme.properties." "Pass the folder that holds the theme types (login, account, email)."
    else if badNames != [ ] then
      refuse "A ConfigMap cannot hold these file names: ${lib.concatStringsSep ", " badNames}." "Use letters, digits, '-', '_', and '.' only."
    else if size > 1048576 then
      refuse "The files are ${toString size} bytes, and a ConfigMap holds at most 1048576." "Make the fonts or pictures smaller."
    else
      {
        inherit data items;
      };

  builtinThemes = [
    "base"
    "keycloak"
  ];

  validUrl = u: builtins.isString u && builtins.match "https?://[^/]+(/.*)?" u != null;
in
{
  meta = {
    name = "keycloak";
    version = release;
    description = "Keycloak, an identity and access management server, with its database on PostgreSQL";
    owner = "platform";
    # Upstream's supported configurations page
    # (docs/guides/server/supported-configurations.adoc) names OpenShift 4.18
    # to 4.21, which corresponds to Kubernetes API 1.31 to 1.34. It states no
    # other range. Keycloak calls no Kubernetes API, so no version is known
    # to fail and none is refused. Move `supported` with `release`.
    warnings.imageVolumeFeatureGate.description = "`themes` names an image on Kubernetes 1.33 or 1.34, where image volumes require the `ImageVolume` feature gate";
    k8s.supported = {
      minVersion = "1.31";
      maxVersion = "1.34";
      source = "Keycloak's supported configurations page, which lists OpenShift 4.18 to 4.21 (Kubernetes 1.31 to 1.34)";
    };
  };

  deps.database.assertions = kix.contracts.postgresDatabase.assertions;

  # On 1.33 and 1.34 the API server accepts image volumes only when the
  # administrator turned the feature gate on, which Kix cannot see.
  warnings =
    {
      config,
      clusterConfig ? { },
      ...
    }:
    let
      k8s = clusterConfig.k8sVersion or null;
    in
    lib.optional
      (
        lib.any isImageTheme (builtins.attrValues config.themes)
        && k8s != null
        && kix.versionAtLeast k8s "1.33" != false
        && kix.versionAtLeast k8s "1.35" == false
      )
      {
        rule = "imageVolumeFeatureGate";
        message = "On Kubernetes ${k8s}, a theme from an image needs the ImageVolume feature gate on the API server and the kubelets, and Kix cannot see whether it is on. Without it the deploy fails at the Job that checks the themes. Turn the gate on, upgrade to Kubernetes 1.35 or newer, or give the theme as a folder.";
      };

  assertions =
    {
      config,
      clusterConfig ? { },
      ...
    }:
    let
      k8s = clusterConfig.k8sVersion or null;
      fromImages = builtins.attrNames (lib.filterAttrs (_: isImageTheme) config.themes);
    in
    lib.optional (fromImages != [ ]) {
      assertion = k8s == null || kix.versionAtLeast k8s "1.33" != false;
      option = "themes.${builtins.head fromImages}";
      message = "A theme from an image needs Kubernetes 1.33 or newer, but k8sVersion is ${toString k8s}.";
      fix = "Give the theme as a folder, or upgrade the cluster to Kubernetes 1.35 or newer and update k8sVersion.";
    };

  options = {
    image = kix.options.image {
      repository = "quay.io/keycloak/keycloak";
      tag = release;
      digest = "sha256:2fb894a2f22d48cecaf538fa7c552e6cbd8958dbd4f39f5c2718fbdf37778b17";
    };
    # Upstream's sizing guide starts at 1250 MB of memory per pod. The JVM
    # takes 70% of the memory limit as heap (JAVA_OPTS_KC_HEAP in kc.sh).
    resources = kix.options.resources {
      requests = {
        cpu = "500m";
        memory = "1250Mi";
      };
      limits = {
        cpu = "2";
        memory = "2Gi";
      };
    };
    env = kix.options.env // {
      description = "Extra environment variables for Keycloak options the package does not set (`KC_*`): a string, a `fieldRef` source, or a `secretKeyRef` source naming a Secret managed outside Kix with `kix.untrackedRef`. The database, bootstrapAdmin, ports, proxy, health, metrics, and cache variables are set by the package. `KC_HOSTNAME` replaces the routed URL and must be a URL with a scheme.";
    };
    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "--log-level=INFO,org.keycloak.events:DEBUG" ];
      description = "Extra arguments to `kc.sh start`. Options the package sets through environment variables, `--optimized`, and `--hostname` are refused.";
    };
    themes = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.either lib.types.path (
          lib.types.submodule {
            options = {
              image = kix.options.image {
                description = "Image that holds the theme, mounted read-only. Needs Kubernetes 1.35 or newer (1.33 and 1.34 with the `ImageVolume` feature gate) and containerd 2.1 or CRI-O 1.31 on the nodes.";
              };
              path = lib.mkOption {
                type = lib.types.str;
                default = "";
                example = "theme/example";
                description = "Folder in the image that holds the theme types, such as `login`. Empty means the top of the image.";
              };
            };
          }
        )
      );
      default = { };
      example = lib.literalExpression "{ example = ./themes/example; }";
      description = "Themes by name, mounted at `/opt/keycloak/themes/<name>`. A theme is a folder with a folder per theme type, such as `login/theme.properties` (text files only, at most 1 MiB), or `{ image; path; }` for one that comes from an image. A realm uses a theme once its theme setting names it. A changed theme restarts Keycloak.";
    };
    ingress = kix.options.ingress;
    metrics = kix.options.monitor;
  };

  build = [
    (
      {
        self,
        config,
        scope,
        kix,
        database,
        bootstrapAdmin,
        prometheus ? null,
        smtp ? null,
        ...
      }:
      let
        # Keycloak keeps each realm's mail settings, sender and login
        # included, in the realm. The dependency only opens the network
        # path to the server.
        relay = kix.contracts.smtp.helpers.server { inherit scope smtp; };
        # Only `metrics.enabled` decides KC_METRICS_ENABLED. Wiring a
        # prometheus dependency changes the Service and the ServiceMonitor
        # but not the pod template, so it does not restart Keycloak.
        metricsOn = config.metrics.enabled;

        replicas = kix.availability.pick availability {
          none = 1;
          pod = 2;
          node = 2;
          zone = 2;
        };
        scraped = metricsOn && prometheus != null;

        admin = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "bootstrapAdmin";
          dep = bootstrapAdmin;
          keys = [
            "username"
            "password"
          ];
        };

        # `out.url` and the issuers derive from this, so a `KC_HOSTNAME`
        # from env must be a literal URL. `kc.sh start` refuses to run
        # without a hostname, so a missing URL fails evaluation.
        hostname =
          if config.env ? KC_HOSTNAME then
            if validUrl config.env.KC_HOSTNAME then
              lib.removeSuffix "/" config.env.KC_HOSTNAME
            else
              scope.fail {
                option = "env.KC_HOSTNAME";
                message = "env.KC_HOSTNAME must be a URL with a scheme, such as \"https://auth.example.com\"; got ${builtins.toJSON config.env.KC_HOSTNAME}. Keycloak builds its issuer URLs from it.";
              }
          else if self.exposure.urlOrNull != null then
            self.exposure.urlOrNull
          else
            scope.fail {
              message = "Keycloak needs its public URL, and nothing routes to this instance.";
              fix = "Set ingress.host (or cluster.domain) with an ingress controller or a gateway in the cluster, or set env.KC_HOSTNAME to the URL clients reach, such as \"https://auth.example.com\".";
            };

        # The contract's `tls` is true, false, or null (the provider cannot
        # tell). Only true is acted on: `prefer` would accept a plaintext
        # connection from a server that should speak TLS.
        dbTls = (database.out.tls or null) == true;

        ownedGroups = [
          {
            vars = {
              KC_DB = "postgres";
              KC_DB_URL_HOST = database.out.host;
              KC_DB_URL_PORT = toString database.out.port;
              KC_DB_URL_DATABASE = database.out.database;
              KC_DB_USERNAME = database.out.credentials.out.keyRef "username";
              KC_DB_PASSWORD = database.out.credentials.out.keyRef "password";
            }
            // lib.optionalAttrs dbTls { KC_DB_URL_PROPERTIES = "?sslmode=require"; };
            # KC_DB_URL replaces the host, port, and database above.
            names = [ "KC_DB_URL" ];
            from = "the database dependency";
            fix =
              "Wire a different database instance through deps.database instead."
              + lib.optionalString dbTls " KC_DB_URL_PROPERTIES is set because the database's out.tls is true.";
          }
          {
            vars = {
              KC_BOOTSTRAP_ADMIN_USERNAME = admin.out.keyRef "username";
              KC_BOOTSTRAP_ADMIN_PASSWORD = admin.out.keyRef "password";
            };
            from = "the bootstrapAdmin dependency";
            fix = "Wire a different secret through deps.bootstrapAdmin instead.";
          }
          {
            vars = {
              KC_HTTP_ENABLED = "true";
              KC_HTTP_PORT = toString httpPort;
              KC_HTTP_MANAGEMENT_PORT = toString managementPort;
              # The probes speak plain HTTP. The management port follows the
              # main interface's scheme unless this is set, so HTTPS options
              # in env would otherwise fail every probe.
              KC_HTTP_MANAGEMENT_SCHEME = "http";
              KC_HEALTH_ENABLED = "true";
              KC_PROXY_HEADERS = "xforwarded";
            };
            # The route, the probes, and the issuer URLs assume the root
            # path on both ports. KC_HTTP_MANAGEMENT_HEALTH_ENABLED = false
            # moves the health endpoints to the routed http port.
            names = [
              "KC_HTTP_RELATIVE_PATH"
              "KC_HTTP_MANAGEMENT_RELATIVE_PATH"
              "KC_HTTP_MANAGEMENT_HEALTH_ENABLED"
            ];
            from = "the package, so the Service, the probes, the route, and out.issuerUrl match the container";
          }
          {
            vars = {
              KC_CACHE = "ispn";
              KC_CACHE_STACK = "jdbc-ping";
              # JGroups binds to a site-local address by default, which a
              # pod CIDR outside RFC 1918 does not have.
              KC_CACHE_EMBEDDED_NETWORK_BIND_ADDRESS = {
                valueFrom.fieldRef.fieldPath = "status.podIP";
              };
            };
            # The peer policy opens the default JGroups ports between pod
            # IPs. A moved port, an advertised external address, or a
            # custom Infinispan stack would leave the pods unable to reach
            # each other under default deny.
            names = [
              "KC_CACHE_EMBEDDED_NETWORK_BIND_PORT"
              "KC_CACHE_EMBEDDED_NETWORK_EXTERNAL_PORT"
              "KC_CACHE_EMBEDDED_NETWORK_EXTERNAL_ADDRESS"
              "KC_CACHE_CONFIG_FILE"
            ];
            from = "the package, which clusters the replicas through the database (jdbc-ping) on the ports its <instance>-jgroups policy opens";
          }
          {
            vars = lib.optionalAttrs metricsOn { KC_METRICS_ENABLED = "true"; };
            names = lib.optional (!metricsOn) "KC_METRICS_ENABLED";
            from = "the metrics.enabled option";
            fix =
              if metricsOn then
                "Remove it from env."
              else
                "Remove it from env, and set metrics.enabled = true to serve metrics.";
          }
        ];

        themes = lib.mapAttrs checkThemeName config.themes;
        folderThemes = lib.mapAttrs themeFiles (lib.filterAttrs (_: t: !isImageTheme t) themes);
        imageThemes = lib.filterAttrs (_: isImageTheme) themes;
        # Not the selector labels, which would put the check behind the Service.
        checkLabels.app = "${name}-theme-check";

        env = kix.mkEnvVars (
          lib.optionalAttrs (themes != { }) { KC_SPI_THEME__STATIC_MAX_AGE = "3600"; }
          // kix.mergeEnv {
            inherit scope;
            owned = ownedGroups;
          } config.env
          // {
            KC_HOSTNAME = hostname;
          }
        );

        # kc.sh reads an option as a flag or as its KC_ variable, so each
        # owned variable's flag is refused too. Keycloak parses flags with
        # picocli, which reads an option only in its `--name` form
        # (ConfigArgsConfigSource.java upstream).
        ownedFlags = map (g: {
          names = map flagOf (builtins.attrNames (g.vars or { }) ++ g.names or [ ]);
          inherit (g) from;
        }) ownedGroups;

        args = kix.mergeArgs {
          inherit scope;
          parser = "gnu";
          args = [
            "start"
            {
              names = [ "--optimized" ];
              reason = "Keycloak must run its build step at startup so its database, health, and metrics settings take effect.";
            }
            {
              names = [ "--hostname" ];
              from = "the instance's Ingress or Gateway route (or env.KC_HOSTNAME)";
              fix = "Remove it from extraArgs, and set ingress.host (or cluster.domain) or env.KC_HOSTNAME instead.";
            }
          ]
          ++ ownedFlags;
        } config.extraArgs;

        realmPath =
          field: realm:
          if builtins.isString realm && builtins.match "[^/?#[:space:]]+" realm != null then
            "/realms/${realm}"
          else
            scope.fail {
              message = "${field} takes a realm name without '/', '?', '#', or spaces; got ${builtins.toJSON realm}.";
            };

        httpProbe = path: {
          httpGet = {
            inherit path;
            port = "management";
          };
        };
      in
      {
        themes = lib.mapAttrs (
          theme: files:
          scope.mkResource {
            apiVersion = "v1";
            kind = "ConfigMap";
            name = "${name}-theme-${theme}";
            inherit (files) data;
          }
        ) folderThemes;

        # Pulls the theme images and looks for each theme, so that a missing
        # image or a wrong path stops the deploy while the old pods still run
        # (see the header). It runs in Keycloak's image, which has a shell and
        # which the new pods need too.
        themeCheck =
          if imageThemes == { } then
            null
          else
            {
              name = "${name}-theme-check";
              labels = checkLabels;
              spec = {
                backoffLimit = 1;
                template.metadata.labels = checkLabels;
                template.spec = {
                  restartPolicy = "Never";
                  automountServiceAccountToken = false;
                  enableServiceLinks = false;
                  containers = [
                    {
                      name = "theme-check";
                      image = kix.image.ref config.image;
                      imagePullPolicy = config.image.pullPolicy;
                      command = [
                        "/bin/bash"
                        "-c"
                        ''
                          status=0
                          for folder in "$@"; do
                            if ! ls "/themes/$folder"/*/theme.properties; then
                              echo "No <type>/theme.properties, such as login/theme.properties, in the image of the theme ''${folder%%/*}. Set themes.''${folder%%/*}.path to the folder that holds the theme types."
                              status=1
                            fi
                          done
                          exit "$status"
                        ''
                        "theme-check"
                      ]
                      ++ lib.mapAttrsToList (
                        theme: source:
                        lib.concatStringsSep "/" (
                          [ theme ] ++ builtins.filter (p: p != null) [ (imagePath theme source.path) ]
                        )
                      ) imageThemes;
                      terminationMessagePolicy = "FallbackToLogsOnError";
                      securityContext = {
                        runAsNonRoot = true;
                        runAsUser = 1000;
                        allowPrivilegeEscalation = false;
                        readOnlyRootFilesystem = true;
                        capabilities.drop = [ "ALL" ];
                      };
                      resources = {
                        requests = {
                          cpu = "10m";
                          memory = "16Mi";
                        };
                        limits.memory = "64Mi";
                      };
                    }
                  ];
                };
              };
            }
            # The whole image, without `subPath`, so that the message above
            # can name a wrong path.
            |> kix.withMounts (
              lib.mapAttrsToList (
                theme: source:
                kix.mount.image {
                  name = "theme-${theme}";
                  mountPath = "/themes/${theme}";
                  inherit (source) image;
                }
              ) imageThemes
            )
            |> scope.mkJob;

        deployment =
          {
            inherit name;
            requires = builtins.filter (p: p != null) [ self.themeCheck ];
            # Two patch releases of one minor may share a database
            # (upstream's guide "Checking if rolling updates are possible").
            dataVersion = kix.image.minorVersion config.image;
            spec = {
              inherit replicas;
              # Pods of an older minor release must not run against a
              # schema the new release migrated; see the header.
              strategy.type = "Recreate";
              progressDeadlineSeconds = startupSeconds + 60;
              selector.matchLabels = scope.selectorLabels;
              # A changed database password restarts the pods, which read
              # it once at start. A `secret-ref` has no content hash. The
              # bootstrap secret has no annotation: Keycloak reads it only
              # on the first start, so a restart for it would change nothing.
              template.metadata.annotations =
                lib.filterAttrs (_: v: v != null) {
                  "checksum/database" = database.out.credentials.out.contentHash or null;
                }
                // lib.mapAttrs' (
                  theme: _: lib.nameValuePair "checksum/theme-${theme}" self.themes.${theme}.out.contentHash
                ) folderThemes;
              template.spec = {
                automountServiceAccountToken = false;
                # A Service named kc-<x> would inject KC_<X>_SERVICE_HOST
                # and KC_<X>_PORT, which Keycloak reads as options.
                enableServiceLinks = false;
                # Kubernetes default: Keycloak's own shutdown delay and
                # timeout are seconds long.
                terminationGracePeriodSeconds = 30;
                containers = [
                  {
                    name = "keycloak";
                    image = kix.image.ref config.image;
                    imagePullPolicy = config.image.pullPolicy;
                    inherit args env;
                    ports = [
                      (kix.port "http" httpPort)
                      (kix.port "management" managementPort)
                      (kix.port "jgroups" jgroupsPort)
                      (kix.port "jgroups-fd" jgroupsFdPort)
                    ];
                    # /health/started answers 503 until the build step and
                    # the schema migration finish.
                    startupProbe = httpProbe "/health/started" // {
                      periodSeconds = 10;
                      timeoutSeconds = 5;
                      failureThreshold = startupSeconds / 10;
                    };
                    # /health/live does not check the database, so a
                    # database outage does not restart every pod.
                    livenessProbe = httpProbe "/health/live" // {
                      periodSeconds = 10;
                      timeoutSeconds = 5;
                      failureThreshold = 6;
                    };
                    # /health/ready includes the database connection pool
                    # check only while metrics are enabled; Keycloak ties
                    # that check to KC_METRICS_ENABLED.
                    readinessProbe = httpProbe "/health/ready" // {
                      periodSeconds = 5;
                      timeoutSeconds = 3;
                      failureThreshold = 3;
                    };
                    resources = config.resources;
                    # The root filesystem stays writable: `start` without
                    # `--optimized` rewrites /opt/keycloak/lib/quarkus on
                    # every boot. 1000 is the image's `keycloak` user.
                    securityContext = {
                      runAsNonRoot = true;
                      runAsUser = 1000;
                      allowPrivilegeEscalation = false;
                      capabilities.drop = [ "ALL" ];
                    };
                  }
                ];
              };
            };
          }
          # `withMounts [ ]` would add empty lists to an instance without
          # a theme.
          |> (
            if themes == { } then
              lib.id
            else
              kix.withMounts (
                lib.mapAttrsToList (
                  theme: files:
                  kix.mount.configMap self.themes.${theme} {
                    mountPath = "/opt/keycloak/themes/${theme}";
                    readOnly = true;
                    inherit (files) items;
                  }
                ) folderThemes
                ++ lib.mapAttrsToList (
                  theme: source:
                  kix.mount.image {
                    name = "theme-${theme}";
                    mountPath = "/opt/keycloak/themes/${theme}";
                    inherit (source) image;
                    subPath = imagePath theme source.path;
                  }
                ) imageThemes
              )
          )
          |> scope.mkDeployment;

        # The management port joins the Service only when something
        # scrapes it, and the route sends only the http port.
        service =
          self.deployment
          |> kix.service.fromWorkload {
            inherit name;
            ports = [
              {
                name = "http";
                port = httpPort;
                targetPort = "http";
              }
            ]
            ++ lib.optional scraped {
              name = "metrics";
              port = managementPort;
              targetPort = "management";
            };
          }
          |> scope.mkResource;

        # Kix derives peer rules only for a StatefulSet's pods, so this
        # policy admits the JGroups ports between the instance's own pods.
        # The derived policies of the Deployment cover everything else.
        peers =
          if replicas > 1 then
            let
              # Read only when the scope has an enforcer (kix.operandPolicy).
              netpol = scope.networkPolicyEnforcer.netpol;
              selector = self.deployment.out.selector;
              ports = map (port: {
                inherit port;
                protocol = "TCP";
              }) jgroupsPorts;
            in
            kix.operandPolicy {
              inherit scope selector;
              name = "${name}-jgroups";
              operandOf = null;
              ingress = [
                (netpol.mkCallerIngressRule {
                  callerSelector = selector;
                  callerNamespace = scope.namespaceName;
                  inherit ports;
                })
              ];
              egress = [
                (netpol.mkServiceEgressRule {
                  inherit selector ports;
                  namespace = scope.namespaceName;
                  sourceNamespace = scope.namespaceName;
                })
              ];
            }
          else
            null;

        mailEgress = kix.contracts.smtp.helpers.egressPolicy {
          inherit scope;
          smtp = relay;
          name = "${name}-mail-egress";
          selector = self.deployment.out.selector;
        };

        root = {
          resource = self.service;
          requires = builtins.filter (p: p != null) [ self.peers ];
          out = kix.contracts.experimental.oidcProvider.check scope {
            version = kix.image.version config.image;
            url = hostname;
            issuerUrl = realm: "${hostname}${realmPath "out.issuerUrl" realm}";
            # Keycloak computes every URL it issues from KC_HOSTNAME, so a
            # token from the in-cluster address carries the public issuer.
            endpoints =
              realm:
              let
                path = realmPath "out.endpoints" realm;
                internal = self.service.out.url { port = httpPort; };
              in
              {
                authorizationUrl = "${hostname}${path}/protocol/openid-connect/auth";
                tokenUrl = "${internal}${path}/protocol/openid-connect/token";
                userinfoUrl = "${internal}${path}/protocol/openid-connect/userinfo";
              };
          };
        };
      }
    )
    (kix.expose { service = "service"; })
    # DI passes a build function only the arguments its formals name, so
    # the wrapper names every argument kix.monitor reads.
    (
      {
        self,
        config,
        scope,
        lib,
        prometheus ? null,
        ...
      }@args:
      let
        ns = scope.namespaceName;
        # The Service carries the instance name.
        sel = ''namespace="${ns}",service="${name}"'';
      in
      kix.monitor {
        service = "service";
        alerts = {
          KeycloakDown = {
            expr = kix.targetDownExpr { selector = sel; };
            "for" = "10m";
            severity = "critical";
            summary = "Keycloak is down.";
            description = "No replica of Keycloak ${ns}/${name} has answered a scrape for 10 minutes, so nobody can log in to the applications that use it, and their token refreshes fail. Check the pods of the Deployment ${name} in ${ns} and their logs.";
          };
          KeycloakDatabasePoolExhausted = {
            expr = "max by (namespace, service, pod) (agroal_awaiting_count{${sel}}) > 0";
            "for" = "15m";
            severity = "warning";
            summary = "Keycloak requests wait for a database connection.";
            description = "On Keycloak pod {{ $labels.namespace }}/{{ $labels.pod }}, {{ $value | humanize }} threads have waited for a database connection at every check for 15 minutes, so logins and token requests are slow or time out. Check the database's load and slow queries before raising the pool size (`KC_DB_POOL_MAX_SIZE` in env), since more connections can overload the database.";
          };
        };
      } args
    )
  ];
}
