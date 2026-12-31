# Options of the grafana package. Kept free of `scope` so
# `docs/nix/reference.nix` can evaluate options statically.
{
  lib,
  kix,
  release,
}:
let
  autoDatasourceOption =
    kind: dep: defaultName: defaultUid: extraOptions:
    lib.mkOption {
      type = lib.types.submodule {
        options = extraOptions // {
          name = lib.mkOption {
            type = lib.types.str;
            default = defaultName;
            description = "Display name in the datasource picker.";
          };
          uid = lib.mkOption {
            type = lib.types.str;
            default = defaultUid;
            description = "Stable identifier that dashboards refer to.";
          };
        };
      };
      default = { };
      description = "Name and uid of the ${kind} datasource wired from the `${dep}` dependency.";
    };

  iniValue = lib.types.nullOr (
    lib.types.oneOf [
      lib.types.bool
      lib.types.int
      lib.types.float
      lib.types.str
    ]
  );

  sidecarOptions = kind: label: searchNamespace: {
    enabled = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run the k8s-sidecar container that loads ${kind} from labelled ConfigMaps or Secrets.";
    };
    searchNamespace = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = searchNamespace;
      description = "Namespace the sidecar searches (k8s-sidecar's NAMESPACE): `ALL` or one namespace name. Null leaves NAMESPACE unset, so the sidecar searches Grafana's own namespace.";
    };
    label = lib.mkOption {
      type = lib.types.nonEmptyStr;
      default = label;
      description = "Label key that marks a ConfigMap or Secret as holding ${kind}.";
    };
    labelValue = lib.mkOption {
      type = lib.types.str;
      default = "1";
      description = "Value of `label` that the sidecar matches.";
    };
  };
in
{
  image = kix.options.image {
    repository = "docker.io/grafana/grafana";
    tag = release;
    digest = "sha256:5733544633c2af3000acf7cb689848aaa9a87f8562d15e3f27b3f0f1341263a7";
  };
  resources = kix.options.resources {
    requests = {
      cpu = "100m";
      memory = "128Mi";
    };
    limits = {
      cpu = "1";
      memory = "1Gi";
    };
  };
  settings = lib.mkOption {
    type = lib.types.attrsOf (lib.types.attrsOf iniValue);
    default = { };
    example = {
      server.root_url = "https://grafana.example.com";
      "auth.generic_oauth" = {
        enabled = true;
        client_id = "grafana";
      };
    };
    description = ''
      grafana.ini sections and keys, merged over the package defaults. The
      package disables calls to grafana.com (`analytics.reporting_enabled`,
      `analytics.check_for_updates`, `analytics.check_for_plugin_updates`,
      `plugins.public_key_retrieval_disabled`, `plugins.preinstall_disabled`,
      and `news.news_feed_enabled`), sets `log.mode = "console"`, sets data
      proxy timeouts, and sets `server.root_url` from the route. A null value
      removes a key. The `paths` section, `server.http_port`,
      `security.admin_user`, and `security.admin_password` are refused because
      the mounts, Service, and `grafanaAdmin` dependency own them, and so is
      `security.secret_key` while `grafanaSecretKey` is wired. Pass
      credentials through `env` (`secretKeyRef`) or `$__file{...}` rather than
      writing them into this ConfigMap.
    '';
  };
  env = kix.options.env // {
    description = "Extra environment variables for Grafana, such as `GF_<SECTION>_<KEY>` settings: a string, a `fieldRef` source, or a `secretKeyRef` source naming a Secret managed outside Kix with `kix.untrackedRef`. The `GF_PATHS_*` variables and the administrator login from `grafanaAdmin` are refused.";
  };
  sidecar = {
    image = kix.options.image {
      repository = "quay.io/kiwigrid/k8s-sidecar";
      tag = "2.19.0";
      digest = "sha256:5d45a588f541d2bd6c1009c790f3e8c26d50c50a97c34ac4aac22cb66cce8d73";
      description = "Image for the k8s-sidecar containers that load dashboards and datasources from labelled ConfigMaps and Secrets.";
    };
    # k8s-sidecar 2.19.0 holds about 80 MiB once synced and peaks near
    # 105 MiB during the initial sync, so a 100Mi limit OOM-kills it.
    resources = kix.options.resources {
      requests = {
        cpu = "50m";
        memory = "96Mi";
      };
      limits = {
        cpu = "100m";
        memory = "256Mi";
      };
      description = "Resources for each k8s-sidecar container.";
    };
    sources = {
      configMaps = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Load dashboards and datasources from ConfigMaps matching `sidecar.dashboards` and `sidecar.datasources` labels. Grants Grafana cluster-wide ConfigMap read access regardless of `searchNamespace`.";
      };
      secrets = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Also load dashboards and datasources from labelled Secrets. Grants Grafana cluster-wide Secret read access; enable only when a datasource definition cannot read its credential from Grafana's environment, or when the address in a `*.url` key contains a login. Such an address belongs in a Secret, because more people can usually read ConfigMaps.";
      };
    };
    dashboards = sidecarOptions "dashboards" "grafana_dashboard" "ALL";
    datasources = sidecarOptions "datasources" "grafana_datasource" null;
  };
  initChownData = {
    enabled = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Run a root init container that chowns /var/lib/grafana to 472:472
        before Grafana starts. Enable only when the storage driver ignores
        `fsGroup`. Carries `CHOWN` and `DAC_OVERRIDE` so root can traverse
        mode-0700 directories Grafana created on prior starts.
      '';
    };
    image = kix.options.image {
      repository = "docker.io/library/busybox";
      tag = "1.38.0";
      digest = "sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5";
      description = "Image of the init-chown-data container.";
    };
  };
  prometheusDatasource =
    autoDatasourceOption "Prometheus" "prometheusServer" "Prometheus" "prometheus"
      { };
  alertmanagerDatasource =
    autoDatasourceOption "Alertmanager" "alertmanager" "Alertmanager" "alertmanager"
      { };
  lokiDatasource = autoDatasourceOption "Loki" "loki" "Loki" "loki" {
    tenants = lib.mkOption {
      type = lib.types.listOf (
        lib.types.addCheck lib.types.str kix.contracts.loki.helpers.validTenant
        // {
          description = "Loki tenant ID (1 to 150 ASCII letters, digits, or !-_.*'(), excluding \".\" and \"..\")";
        }
      );
      default = [ ];
      example = [
        "team-a"
        "team-b"
      ];
      description = ''
        Tenant IDs queried by the Loki datasource, sent in the
        `X-Scope-OrgID` header. Required when `deps.loki` has
        `out.tenants.enabled = true`, and rejected when `out.tenants.enabled`
        is `false` (where Loki ignores the header). Listing multiple tenants
        queries across all of them (`a|b`) and requires
        `settings.querier.multi_tenant_queries_enabled = true` on the Loki
        instance. `X-Scope-OrgID` only identifies tenants and does not
        authenticate requests.
      '';
    };
  };
  tempoDatasource = autoDatasourceOption "Tempo" "tempo" "Tempo" "tempo" { };
  datasources = lib.mkOption {
    type = lib.types.listOf (
      lib.types.submodule {
        freeformType = lib.types.attrsOf lib.types.anything;
        options = {
          name = lib.mkOption {
            type = lib.types.nonEmptyStr;
            description = "Display name in the datasource picker.";
          };
          type = lib.mkOption {
            type = lib.types.nonEmptyStr;
            description = "Datasource plugin id, such as `prometheus`, `loki`, or `postgres`.";
          };
        };
      }
    );
    default = [ ];
    example = [
      {
        name = "Pyroscope";
        type = "grafana-pyroscope-datasource";
        uid = "pyroscope";
        url = "https://pyroscope.example.com";
        access = "proxy";
      }
    ];
    description = "Datasources provisioned after the wired ones, in Grafana's provisioning format. Under default deny Grafana gets no automatic egress to their URLs; add a network policy that allows it. Because entries land in a ConfigMap, credentials in `secureJsonData`, `password`, or `basicAuthPassword` must use a reference Grafana expands (`$VAR` from `env` or `$__file{<path>}`); literal strings are refused.";
  };
  deleteDatasources = lib.mkOption {
    type = lib.types.listOf (
      lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Name of the datasource to delete before provisioning.";
          };
          orgId = lib.mkOption {
            type = lib.types.int;
            default = 1;
            description = "Organization ID of the datasource to delete.";
          };
        };
      }
    );
    default = [ ];
    example = [ { name = "Prometheus"; } ];
    description = ''
      Datasources Grafana deletes from its database by name before
      provisioning. Grafana matches provisioned datasources by name, so
      renaming one while keeping its uid fails unless the old name is listed
      here. Deleting a nonexistent name is a no-op.
    '';
  };
  ingress = kix.options.ingress // {
    host = kix.options.ingress.host // {
      description = "Public hostname of Grafana's route. Null means no route: Grafana does not default to `<instance>.<cluster.domain>` because the route also serves unauthenticated `/metrics`.";
    };
  };
  metrics = kix.options.monitor;
  oidc = kix.contracts.oidc.options {
    scopes = [
      "openid"
      "profile"
      "email"
    ];
    autoLogin = "`auth.generic_oauth.auto_login`";
  };
  mail = kix.contracts.smtp.options;
}
