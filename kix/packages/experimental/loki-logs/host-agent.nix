# What the loki-logs agents share: the Loki sink, the VRL the host agents
# run, the settings locks and option, the parts of a host agent, and its
# alerts. host-auth.nix and audit.nix build their agents from it, and
# default.nix the pod log agent.
#
# A host agent is a DaemonSet of its own, with its own ServiceAccount (no
# token, no RBAC), ConfigMap, and metrics Service, so it cannot stop the pod
# log agents. Its stream carries `job` and `node`, and nothing else, so a
# Loki retention rule can select it and its label set stays small.
#
# Its Loki sink uses end-to-end acknowledgements, so a read position moves
# only once Loki accepted the lines before it. The positions live on the
# node, so a restarted agent repeats at most the batch in flight and loses
# none, except as each agent's file says.
{
  lib,
  kix,
  vectorAgent,
}:
rec {
  # Loki rejects lines older than reject_old_samples_max_age (168h by
  # default) with a 400, and Vector drops them as sink errors.
  maxAgeSecs = 6 * 24 * 3600;

  # VRL for the host sources: drop an event older than `maxAgeSecs`, and
  # put the node's Kubernetes name, from the variable podSpec sets, in
  # `.node` for the `node` label. Vector does not expand variables in its
  # config unless told to, and that would expand them in `settings` too.
  hostEvent = ''
    if to_unix_timestamp(timestamp!(.timestamp)) < to_unix_timestamp(now()) - ${toString maxAgeSecs} {
      abort
    }
    .node = get_env_var!("VECTOR_SELF_NODE_NAME")
  '';

  # Return a Loki sink of `inputs` with `labels`. `endpoint` is the base
  # URL; Vector appends `path` (/loki/api/v1/push). It carries the loki
  # Service's context, so the ConfigMap orders the agents after Loki and
  # lets the network policy admit their traffic.
  lokiSink = endpoint: inputs: codec: labels: {
    type = "loki";
    inherit inputs endpoint labels;
    encoding.codec = codec;
  };

  # Return the Loki sink of a host source: the stream `job`, and the `node`
  # field as a label only. Acknowledgements hold the source's read position
  # until Loki accepted the lines.
  hostSink =
    endpoint: inputs: codec: job:
    lokiSink endpoint inputs codec {
      inherit job;
      node = "{{ node }}";
    }
    // {
      remove_label_fields = true;
      acknowledgements.enabled = true;
    };

  # Return the paths each host agent's `settings` may not change, on top of
  # the ones every agent locks. A key given as `{ key; use; }` names the
  # option that sets it.
  lockedSource =
    source: keys:
    map (
      k:
      if builtins.isAttrs k then
        {
          path = [
            "sources"
            source
            k.key
          ];
          inherit (k) use;
        }
      else
        [
          "sources"
          source
          k
        ]
    ) ([ "type" ] ++ keys);

  settingsOption =
    description: example:
    lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      inherit example description;
    };

  # Return the alert rules of a host agent whose metrics Service is
  # `service`: errors and unintended drops in `components`. They count a
  # counter's first error too. A drop of an event older than six days is
  # intended, so it does not count.
  agentAlerts =
    {
      scope,
      name,
      prefix,
      service,
      components,
      what,
    }:
    let
      sel = ''namespace="${scope.namespaceName}",service="${service}",component_id=~"${lib.concatStringsSep "|" components}"'';
      by = "namespace, service, pod, component_id";
      # Vector creates a counter at its first count, so increase() sees no
      # rise in a new series. A series that is new in the window counts
      # with its whole value.
      firstOrMore =
        series:
        "sum by (${by}) ((increase(${series}[15m]) > 0) or (${series} unless ${series} offset 15m)) > 0";
    in
    {
      "${prefix}Errors" = {
        expr = firstOrMore "vector_component_errors_total{${sel}}";
        "for" = "5m";
        summary = "The ${what} log agent is reporting errors.";
        description = "Pod {{ $labels.pod }} (${scope.namespaceName}/${name}, component {{ $labels.component_id }}) reported errors in the last 15 minutes, so ${what} events may not reach Loki. Check the pod logs with `kubectl logs -n ${scope.namespaceName} {{ $labels.pod }}`.";
      };
      "${prefix}Discarded" = {
        expr = firstOrMore ''vector_component_discarded_events_total{${sel},intentional="false"}'';
        summary = "The ${what} log agent dropped events.";
        description = "Pod {{ $labels.pod }} (${scope.namespaceName}/${name}, component {{ $labels.component_id }}) unexpectedly dropped {{ $value }} ${what} events in the last 15 minutes. Those events did not reach Loki. Check the pod logs with `kubectl logs -n ${scope.namespaceName} {{ $labels.pod }}`.";
      };
    };

  # Return the parts of a host agent, named `<key><Part>`: a ConfigMap of
  # `settings`, a ServiceAccount with no token (it calls no API), a
  # DaemonSet that mounts `hostDir` read-only, and its headless metrics
  # Service. The DaemonSet's selector carries the agent's own name label,
  # so the pod log agents' selector does not match its pods.
  parts =
    {
      scope,
      self,
      config,
      withPriorityClass,
      key,
      agentName,
      settings,
      image,
      hostDir,
      placement ? { },
    }:
    let
      part = suffix: "${key}${suffix}";
    in
    {
      ${part "ConfigMap"} = scope.mkResource {
        apiVersion = "v1";
        kind = "ConfigMap";
        name = "${agentName}-config";
        data.${vectorAgent.configFile} = builtins.toJSON settings;
      };

      ${part "ServiceAccount"} = scope.mkResource {
        apiVersion = "v1";
        kind = "ServiceAccount";
        name = agentName;
        extra.automountServiceAccountToken = false;
      };

      ${part "DaemonSet"} =
        {
          name = agentName;
          spec = {
            selector.matchLabels = scope.selectorLabels // {
              "app.kubernetes.io/name" = agentName;
            };
            template = {
              metadata.annotations."checksum/config" = self.${part "ConfigMap"}.out.contentHash;
              spec = withPriorityClass (
                vectorAgent.podSpec {
                  inherit
                    scope
                    config
                    self
                    image
                    ;
                  name = agentName;
                  serviceAccount = self.${part "ServiceAccount"};
                  podLogs = false;
                }
                // placement
              );
            };
          };
        }
        |> kix.withMounts [
          (kix.mount.configMap self.${part "ConfigMap"} {
            mountPath = vectorAgent.configDir;
            readOnly = true;
          })
          (kix.mount.hostPath {
            name = "host-logs";
            mountPath = hostDir;
            hostPath = hostDir;
            type = "Directory";
            readOnly = true;
          })
        ]
        |> scope.mkDaemonSet;

      ${part "Service"} =
        self.${part "DaemonSet"}
        |> kix.service.fromWorkload {
          name = "${agentName}-metrics";
          # The name label of its pods; see the pod log agents' Service.
          labels."app.kubernetes.io/name" = agentName;
          spec.clusterIP = "None";
        }
        |> scope.mkResource;
    };

  # Return the build entry of a host agent's ServiceMonitor and alert
  # rules, empty when `enabled config` is false. `alerts` takes the scope.
  # The function names every argument kix.monitor reads.
  monitor =
    {
      enabled,
      key,
      agentName,
      alerts,
    }:
    {
      self,
      config,
      scope,
      lib,
      prometheus ? null,
      ...
    }@args:
    lib.optionalAttrs (enabled config) (
      kix.monitor {
        service = "${key}Service";
        port = "metrics";
        name = agentName;
        monitorPart = "${key}ServiceMonitor";
        rulesPart = "${key}PrometheusRules";
        alerts = alerts scope;
      } args
    );
}
