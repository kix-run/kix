# blackbox-exporter: probes addresses from inside the cluster (HTTP, TCP, TLS,
# DNS, gRPC, WebSocket) and alerts when one stops answering or when its
# certificate is about to end.
#
# Installs the exporter's Deployment, a Service, a ConfigMap with its modules,
# and, with a `prometheus` dependency and `metrics.enabled`, a ServiceMonitor
# with one endpoint for each entry of `probes` and a PrometheusRule.
#
# Dependencies:
#   prometheus (optional)   the scraper whose builders it uses. Without one
#                           the exporter runs and nothing asks it to probe.
#   probeCredentials (optional)
#                           a secret mounted at
#                           `/etc/blackbox_exporter_credentials`, one file for
#                           each key, for the `_file` settings of `modules`
#                           such as `password_file` and `ca_file`.
#
# Minimal instance:
#
#   instances.monitoring.blackbox-exporter = {
#     package = packages.experimental.blackbox-exporter;
#     config.probes.website.target = "https://www.example.com/health";
#   };
#
# Series: every series of a probe has the label `probe`, the name of its entry,
# and `instance`, its target. `probe_success` is 1 or 0, and
# `probe_ssl_earliest_cert_expiry` is when the first certificate of the chain
# ends.
#
# Modules: `config.modules` adds to the package's three, which are `http_2xx`
# (the default), `tcp_connect`, and `tcp_tls`. The package's prefer IPv4 and
# fall back to IPv6. The exporter itself prefers IPv6, so a module that names
# no `preferred_ip_protocol` fails on a cluster without IPv6 for a target that
# has both.
#
# A probe of one entrance: set `target` to an address inside the cluster and
# `hostname` to the public name, which the exporter sends as the `Host` header
# and in the TLS handshake. That reads the certificate the cluster serves when
# a CDN with a certificate of its own answers for the public name.
#
# Why a ServiceMonitor and no Probe: Kix derives the network policy between
# the scraper and the exporter from a ServiceMonitor, and derives none from a
# Probe.
#
# Network policy: the exporter may reach addresses outside the cluster on the
# ports its probes name, and on 443 for an HTTP probe, which may be redirected
# there. A probe whose port Kix cannot tell, such as one of a `dns` module,
# opens every port. A target inside the cluster needs an entry in
# `networkPolicy.platformIntents` for the exporter's pods, and the build
# refuses the probe without one. Its rule with `to = "pods"` can name the
# target's `namespace` and `podSelector`, so that the exporter reaches no other
# pod. The target's pods need an entry too, which Kix does not check. The
# exporter probes whatever address a caller names and asks for no login, so
# whoever reaches its Service can use it to look around the network. With
# default deny only the scraper reaches it.
#
# Alerts (all `warning`):
#   BlackboxProbeFailed             a target has failed its probe for 5 minutes.
#   BlackboxCertificateExpiresSoon  a certificate ends within
#                                   `certificateWarnDays`.
#   BlackboxProbeMissing            a probe gives no result, so the other two
#                                   cannot fire.
#
# `out`: the Service's `name`, `fqdn`, and `port`, and `version`.
#
# Escape hatches: `modules` takes everything a module of the exporter's
# configuration takes, `extraArgs` its flags, and `env` its environment, such
# as `HTTPS_PROXY` for a module with `proxy_from_environment`.
#
# Limits: one replica at every availability level, because each replica would
# be scraped and give every series twice. While it is down,
# BlackboxProbeMissing fires. An `icmp` module works only on nodes whose
# `net.ipv4.ping_group_range` includes the exporter's group, 65534, because
# the pod has no added capability. That is untested.

{
  scope,
  lib,
  kix,
}:

let
  release = "v0.30.0";
  name = scope.instanceName;
  port = 9115;
  configDir = "/etc/blackbox_exporter";
  credentialsDir = "/etc/blackbox_exporter_credentials";

  ip4 = {
    preferred_ip_protocol = "ip4";
  };
  defaultModules = {
    http_2xx = {
      prober = "http";
      http = ip4;
    };
    tcp_connect = {
      prober = "tcp";
      tcp = ip4;
    };
    tcp_tls = {
      prober = "tcp";
      tcp = ip4 // {
        tls = true;
      };
    };
  };

  # Settings that hold a credential in clear text (the fields of type `Secret`
  # in config/http_config.go of prometheus/common v0.74.0). Each has a
  # `_file` form.
  credentialKeys = [
    "bearer_token"
    "client_certificate_key"
    "client_secret"
    "credentials"
    "password"
  ];

  # Header names, in lower case, whose value is a login. The exporter takes
  # headers in `headers`, `proxy_connect_header`, and a gRPC module's
  # `metadata`. The setting `authorization` is an attribute set.
  loginHeaders = [
    "authorization"
    "proxy-authorization"
  ];

  # Return true for a URL with a login in it, such as
  # `http://user:password@proxy.example.com`.
  hasLogin = v: builtins.isString v && builtins.match "[^/?#]*(//)?[^/?#]*@.*" v != null;

  # Return the paths under `value`, the setting `parent` at `path`, that hold
  # a credential in clear text.
  credentialsIn =
    path: parent: value:
    builtins.concatLists (
      lib.mapAttrsToList (
        key: v:
        let
          here = "${path}.${key}";
        in
        if builtins.isAttrs v then
          credentialsIn here key v
        else
          lib.optional (
            builtins.elem key credentialKeys
            || (parent == "tls_config" && key == "key")
            || key == "secrets"
            || builtins.elem (lib.toLower key) loginHeaders
            || (key == "proxy_url" && hasLogin v)
          ) here
      ) value
    );
in
{
  meta = {
    version = release;
    description = "Blackbox exporter: probes of HTTP, TLS, and TCP addresses";
    owner = "platform";
  };

  options = {
    image = kix.options.image {
      repository = "quay.io/prometheus/blackbox-exporter";
      tag = release;
      digest = "sha256:d3ba6493692667093eba46635d7ab4ea31bc462825572990faac0bb824bdbd95";
    };

    probes = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            target = lib.mkOption {
              type = lib.types.str;
              example = "https://www.example.com/health";
              description = "What to probe: a URL for an HTTP module, `host:port` for a TCP module.";
            };
            module = lib.mkOption {
              type = lib.types.str;
              default = "http_2xx";
              description = "Name of the module that says how to probe: one of `http_2xx`, `tcp_connect`, and `tcp_tls`, or a key of `modules`.";
            };
            hostname = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "www.example.com";
              description = "Host name to ask `target` for, when it differs from the one in `target`. An HTTP module sends it as the `Host` header and in the TLS handshake, a TCP module in the TLS handshake.";
            };
            interval = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "5m";
              description = "Time between two probes. `null` takes `metrics.interval`. Prometheus treats a series as gone when its last sample is older than 5 minutes, so keep it below that.";
            };
          };
        }
      );
      default = { };
      example = {
        website.target = "https://www.example.com/health";
      };
      description = "Addresses to probe, each by a name of your choice, which becomes the `probe` label of its series.";
    };

    modules = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          freeformType = lib.types.attrsOf lib.types.anything;
          options.prober = lib.mkOption {
            type = lib.types.enum [
              "dns"
              "grpc"
              "http"
              "icmp"
              "tcp"
              "unix"
              "websocket"
            ];
            description = "The protocol of the probe. The settings of the module go under the key of the same name.";
          };
        }
      );
      default = { };
      example = {
        health = {
          prober = "http";
          http = {
            preferred_ip_protocol = "ip4";
            fail_if_body_not_matches_regexp = [ "\"status\":\"ok\"" ];
          };
        };
      };
      description = "Modules of the exporter's configuration, added to `http_2xx`, `tcp_connect`, and `tcp_tls`. One with the same name replaces the package's. They land in a ConfigMap, so a credential written here is refused.";
    };

    certificateWarnDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 14;
      description = "Days a certificate has left when BlackboxCertificateExpiresSoon fires. Set it lower than the days left at which your certificates are renewed.";
    };

    resources = kix.options.resources {
      requests = {
        cpu = "10m";
        memory = "32Mi";
      };
      limits = {
        cpu = "500m";
        memory = "128Mi";
      };
    };

    env = kix.options.env;

    extraArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "--log.level=debug" ];
      description = "Exporter flags appended after the package's. `--config.file` and `--web.listen-address` are refused, because the ConfigMap and the Service depend on them.";
    };

    metrics = kix.options.monitor;
  };

  build = [
    (
      {
        self,
        config,
        clusterConfig,
        probeCredentials ? null,
        ...
      }:
      let
        credentials = kix.contracts.secret.helpers.use {
          inherit scope;
          arg = "probeCredentials";
          dep = probeCredentials;
        };

        inlineCredentials = credentialsIn "modules" "" config.modules;
        modules =
          if inlineCredentials != [ ] then
            scope.fail {
              option = "modules";
              message = "${builtins.concatStringsSep ", " inlineCredentials} would land in a ConfigMap in clear text.";
              fix = "Wire a secret as `deps.probeCredentials` and name its file under ${credentialsDir}: with the `_file` form of a key, with `files` in place of `secrets`, and for an Authorization header with `authorization.credentials_file` or `basic_auth.password_file`. For a proxy with a login, set `proxy_from_environment` and give `HTTPS_PROXY` in `env` from a secret.";
            }
          else
            defaultModules // config.modules;

        unknown = lib.filterAttrs (_: probe: !(modules ? ${probe.module})) config.probes;
        withLogin = builtins.attrNames (lib.filterAttrs (_: probe: hasLogin probe.target) config.probes);

        # Return the namespace in the name of a Service, such as
        # `<service>.<namespace>.svc`, or null for another name.
        namespaceOf =
          host:
          let
            labels = lib.splitString "." (
              lib.removeSuffix ".${clusterConfig.clusterDomain}" (lib.toLower (lib.removeSuffix "." host))
            );
            count = builtins.length labels;
          in
          if count >= 3 && lib.last labels == "svc" then builtins.elemAt labels (count - 2) else null;

        # Return where the probe `p` goes: whether its host is inside the
        # cluster, and the TCP ports it needs, or null for any port.
        destinationOf =
          p:
          let
            # A name with no module is refused below.
            module = modules.${p.module} or { prober = null; };
            inherit (module) prober;
            url = kix.endpoints.parseUrl p.target;
            address = if url != null then url else kix.endpoints.parseHostPort p.target;
            overUdp = prober == "http" && (module.http.enable_http3 or false);
          in
          {
            inCluster = address != null && kix.endpoints.isClusterHost clusterConfig.clusterDomain address.host;
            namespace = if address == null then null else namespaceOf address.host;
            ports =
              if
                address == null
                || address.port == null
                || overUdp
                || !(builtins.elem prober [
                  "grpc"
                  "http"
                  "tcp"
                ])
              then
                null
              else
                [ address.port ] ++ lib.optional (prober == "http") 443;
          };
        outside = builtins.filter (d: !d.inCluster) (map destinationOf (builtins.attrValues config.probes));
        everyPort = builtins.any (d: d.ports == null) outside;
        ports = lib.sort builtins.lessThan (lib.unique (builtins.concatMap (d: d.ports) outside));

        # The policy of a Service's traffic applies to the pod's port, which
        # the target does not give, so an intent for any port passes.
        isOpen =
          destination:
          !(kix.endpoints.egressEnforced scope)
          || kix.endpoints.platformIntentCovers {
            inherit clusterConfig;
            targetNamespace = destination.namespace;
            namespace = scope.namespaceName;
            inherit (scope) selectorLabels;
            targets = [
              "all-pods"
              "apiserver"
              "pods"
            ];
          };
        closed = lib.filterAttrs (
          _: p:
          let
            destination = destinationOf p;
          in
          destination.inCluster && !(isOpen destination)
        ) config.probes;

        # The exporter parses flags with kingpin (blackbox_exporter's main.go).
        args = kix.mergeArgs {
          inherit scope;
          parser = "gnu";
          args = [
            {
              flags = [ "--config.file=${configDir}/blackbox.yml" ];
              reason = "the package mounts its ConfigMap there.";
            }
            {
              flags = [ "--web.listen-address=:${toString port}" ];
              reason = "the probes and the Service use port ${toString port}.";
            }
          ];
        } config.extraArgs;
      in
      {
        configMap =
          if unknown != { } then
            scope.fail (
              lib.mapAttrsToList (probe: p: {
                option = "probes.${probe}.module";
                message = "Probe ${probe} names the module ${p.module}, which does not exist.";
                fix = "Add it to modules, or use one of ${builtins.concatStringsSep ", " (builtins.attrNames modules)}.";
              }) unknown
            )
          else if withLogin != [ ] then
            scope.fail (
              map (probe: {
                option = "probes.${probe}.target";
                message = "The target of probe ${probe} has a login in it, which would land in the ServiceMonitor and in the `instance` label of its series.";
                fix = "Take the login out of the URL, wire a secret as `deps.probeCredentials`, and use a module with `http.basic_auth` and `password_file`.";
              }) withLogin
            )
          else if closed != { } then
            scope.fail (
              lib.mapAttrsToList (probe: p: {
                option = "probes.${probe}.target";
                message = "Probe ${probe} goes to ${p.target}, inside the cluster, and the cluster's network policy stops the exporter from reaching it.";
                fix = "Add an entry to networkPolicy.platformIntents with namespace = \"${scope.namespaceName}\", podSelector.\"app.kubernetes.io/instance\" = \"${name}\", and egress to \"pods\", or to \"apiserver\" for the API server. A rule to \"pods\" that sets `namespace` must name the target's. Give the target's pods an entry with ingress from \"all-pods\".";
              }) closed
            )
          else
            scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              inherit name;
              # JSON is YAML.
              data."blackbox.yml" = builtins.toJSON { inherit modules; };
            };

        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
          extra.automountServiceAccountToken = false;
        };

        deployment =
          {
            inherit name;
            availability = {
              max = "none";
              reason = "Every replica of the blackbox exporter would be scraped, so a second one would give each probe's series twice.";
            };
            spec = {
              replicas = 1;
              selector.matchLabels = scope.selectorLabels;
              template = {
                # The exporter reads its configuration at start.
                metadata.annotations."checksum/config" = self.configMap.out.contentHash;
                spec = {
                  serviceAccountName = self.serviceAccount.out.name;
                  automountServiceAccountToken = false;
                  # A stopping exporter gives running probes up to 30 seconds.
                  terminationGracePeriodSeconds = 35;
                  securityContext = {
                    runAsNonRoot = true;
                    runAsUser = 65534;
                    runAsGroup = 65534;
                    seccompProfile.type = "RuntimeDefault";
                  };
                  containers = [
                    {
                      name = "blackbox-exporter";
                      image = kix.image.ref config.image;
                      imagePullPolicy = config.image.pullPolicy;
                      inherit args;
                      env = kix.mkEnvVars (kix.mergeEnv { inherit scope; } config.env);
                      ports = [ (kix.port "http" port) ];
                      inherit (config) resources;
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        readOnlyRootFilesystem = true;
                        capabilities.drop = [ "ALL" ];
                      };
                      readinessProbe.httpGet = {
                        path = "/-/healthy";
                        port = "http";
                      };
                      livenessProbe.httpGet = {
                        path = "/-/healthy";
                        port = "http";
                      };
                    }
                  ];
                  nodeSelector."kubernetes.io/os" = "linux";
                };
              };
            };
          }
          |> kix.withMounts [
            (kix.mount.configMap self.configMap {
              name = "config";
              mountPath = configDir;
              readOnly = true;
            })
            (kix.mount.secret credentials {
              name = "credentials";
              mountPath = credentialsDir;
              readOnly = true;
            })
          ]
          |> scope.mkDeployment;

        egress =
          if outside == [ ] then
            null
          else
            kix.operandPolicy {
              inherit scope;
              name = "${name}-targets";
              selector = self.deployment.out.selector;
              # The pods are the Deployment's, which is in the build.
              operandOf = null;
              egress =
                (scope.networkPolicyEnforcer.netpol.translateIntentRules {
                  intents.targets.egress = [
                    (
                      {
                        to = "world";
                      }
                      // lib.optionalAttrs (!everyPort) {
                        ports = map (number: {
                          port = number;
                          protocol = "TCP";
                        }) ports;
                      }
                    )
                  ];
                }).egressRules;
            };

        service =
          self.deployment
          |> kix.service.fromWorkload {
            inherit name;
            ports = [
              {
                name = "http";
                inherit port;
                targetPort = "http";
                protocol = "TCP";
              }
            ];
          }
          |> scope.mkResource;

        root = {
          resource = self.service;
          out.version = kix.image.version config.image;
          requires = [
            self.serviceAccount
            self.configMap
            self.deployment
          ];
        };
      }
    )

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
        # A replacement in a relabeling reads `$` as a reference to a group.
        literal = builtins.replaceStrings [ "$" ] [ "$$" ];
        job = ''job="${name}",namespace="${scope.namespaceName}"'';
        probeNames = builtins.attrNames config.probes;
        seriesOf = probe: ''probe_success{${job},probe="${probe}"}'';

        endpointOf =
          probe:
          {
            target,
            module,
            hostname,
            interval,
          }:
          {
            port = "http";
            path = "/probe";
            params = {
              module = [ module ];
              target = [ target ];
            }
            // lib.optionalAttrs (hostname != null) { hostname = [ hostname ]; };
            relabelings = [
              {
                targetLabel = "probe";
                replacement = literal probe;
              }
              {
                targetLabel = "instance";
                replacement = literal target;
              }
            ];
          }
          // lib.optionalAttrs (interval != null) { inherit interval; };
      in
      kix.monitor {
        service = "service";
        port = "http";
        extraEndpoints = lib.mapAttrsToList endpointOf config.probes;
        alerts = lib.optionalAttrs (config.probes != { }) {
          BlackboxProbeFailed = {
            expr = "probe_success{${job}} == 0";
            "for" = "5m";
            severity = "warning";
            summary = "A probed address does not answer as it should.";
            description = "The probe {{ $labels.probe }} of {{ $labels.instance }} has failed for 5 minutes. The address may not answer, may give an answer its module refuses, or may have a certificate that is not valid. The exporter's page on port ${toString port} of Service ${scope.namespaceName}/${name} shows the log of recent probes.";
          };
          BlackboxCertificateExpiresSoon = {
            expr = "probe_ssl_earliest_cert_expiry{${job}} - time() < ${toString config.certificateWarnDays} * 86400";
            "for" = "1h";
            severity = "warning";
            summary = "A probed address serves a certificate that ends soon.";
            description = "A certificate that {{ $labels.instance }} serves (probe {{ $labels.probe }}) ends in {{ $value | humanizeDuration }}, less than ${toString config.certificateWarnDays} days from now. Check what renews it.";
          };
          BlackboxProbeMissing = {
            expr = lib.concatMapStringsSep " or " (probe: "absent(${seriesOf probe})") probeNames;
            "for" = "15m";
            severity = "warning";
            summary = "A probe gives no result.";
            description = "The probe {{ $labels.probe }} has given no result for 15 minutes, so no alert says whether its address answers. Check the blackbox exporter ${scope.namespaceName}/${name} and the scraper that reads its ServiceMonitor.";
          };
        };
      } args
    )
  ];
}
