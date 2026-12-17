# The loki-logs host-auth agent: `<name>-host-auth` on every node, shipping
# login and privilege events from the systemd journal as the stream
# `{job="host-auth", node="<node>"}`.
#
# Vector's journald source runs `journalctl --directory` over
# `hostAuth.journalDirectory`, and the package passes the matches to
# journalctl, so it reads and serialises only the entries that ship. The
# source needs `journalctl`, so the agent runs `hostAuth.image`, the
# release's `-debian` variant. journalctl merges the journal files in time
# order, so the stream stays in the order Loki requires.
#
# Alerts: `LokiLogsHostAuthErrors` and `LokiLogsHostAuthDiscarded`. An agent
# may be quiet for days, so there is no alert for silence.
#
# Limits: a node without `hostAuth.journalDirectory` (a host without
# systemd-journald, such as Talos) keeps that node's host-auth pod from
# starting; the pod log agent is not affected. The image's `journalctl` is
# from systemd 257 (Debian 13), and it skips silently any journal file
# written with features a newer systemd added. On systemd 250 to 257,
# `journalctl --follow` reads the current boot only, so after a node
# reboots, entries the agent had not shipped before the reboot are skipped.
{
  lib,
  kix,
  vectorAgent,
  hostAgent,
  name,
}:
let
  agentName = "${name}-host-auth";
in
{
  options = {
    enabled = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Run a `<name>-host-auth` DaemonSet on every node to ship matching
        systemd journal entries to Loki as `{job="host-auth", node="<node>"}`.
        `hostAuth.journalMatches` controls which entries are sent, and each
        entry is shipped as one JSON line.
      '';
    };

    image = kix.options.image {
      repository = "docker.io/timberio/vector";
      # Upstream's Debian image installs systemd, and with it the
      # `journalctl` the journald source runs
      # (distribution/docker/debian/Dockerfile).
      tag = "${vectorAgent.version}-debian";
      digest = "sha256:66a72f7c2ba5e0a8a188cf8d5ea50eb7f9802b24150190fed33e577eb60bba54";
      description = "Container image for the host-auth agents. This image must include `journalctl`, which is why it defaults to Vector's `-debian` image rather than top-level `image` (`-distroless-libc`).";
    };

    journalDirectory = lib.mkOption {
      type = lib.types.strMatching "/.+";
      default = "/var/log/journal";
      example = "/run/log/journal";
      description = ''
        Path to the systemd journal directory on each node. The host-auth
        agent mounts this directory read-only and passes it to
        `journalctl --directory`. Use `"/run/log/journal"` on nodes that
        keep the journal only in memory. If this directory is missing on a
        node, the host-auth pod on that node cannot start.
      '';
    };

    journalMatches = lib.mkOption {
      type = lib.types.addCheck (lib.types.listOf (lib.types.strMatching "[A-Z0-9_]+=.*|\\+")) (
        l: l == [ ] || (builtins.head l != "+" && lib.last l != "+")
      );
      default = [
        "SYSLOG_FACILITY=4"
        "SYSLOG_FACILITY=10"
      ];
      example = [
        "SYSLOG_FACILITY=4"
        "SYSLOG_FACILITY=10"
        "+"
        "_SYSTEMD_UNIT=ssh.service"
      ];
      description = ''
        `journalctl` match filters that select which journal entries to
        ship. By default, this selects syslog facilities `4` (`auth`) and
        `10` (`authpriv`), which record events from `sshd`, `sudo`, `su`,
        `systemd-logind`, and PAM. `journalctl` combines matches for the
        same field with OR and matches for different fields with AND. Put
        `"+"` between two groups of matches to combine those groups with OR
        (`"+"` cannot be the first or last item). Set `[]` to ship the
        entire journal. These filters set `sources.host_auth.extra_args`,
        which is locked in `hostAuth.settings`.
      '';
    };

    settings = hostAgent.settingsOption ''
      Extra Vector configuration for the host-auth agents, merged into the
      package defaults (sources `host_auth` and `internal_metrics`,
      transform `host_auth_recent`, and sinks `loki` and `metrics`). Set a
      key to `null` to remove a package default. Kix locks the same sink,
      metrics, and `data_dir` keys as in `settings`, plus
      `sources.host_auth.type`, `sources.host_auth.journal_directory` (set
      by `hostAuth.journalDirectory`), and `sources.host_auth.extra_args`
      (set by `hostAuth.journalMatches`).
    '' { sinks.loki.tenant_id = "team-a"; };
  };

  # Return the agent's parts, or none when `hostAuth.enabled` is false.
  parts =
    {
      scope,
      self,
      config,
      lokiUrl,
      withPriorityClass,
    }:
    let
      hostAuth = config.hostAuth;

      settings =
        vectorAgent.mergeConfig
          {
            inherit scope;
            sink = "loki";
            option = "hostAuth.settings";
            locked = hostAgent.lockedSource "host_auth" [
              {
                key = "journal_directory";
                use = "hostAuth.journalDirectory";
              }
              {
                key = "extra_args";
                use = "hostAuth.journalMatches";
              }
            ];
          }
          (lib.recursiveUpdate vectorAgent.agentConfig {
            sources.host_auth = {
              type = "journald";
              journal_directory = hostAuth.journalDirectory;
              extra_args = hostAuth.journalMatches;
            };
            transforms.host_auth_recent = {
              type = "remap";
              inputs = [ "host_auth" ];
              source = hostAgent.hostEvent;
            };
            sinks.loki = hostAgent.hostSink lokiUrl [ "host_auth_recent" ] "json" "host-auth";
          })
          hostAuth.settings;
    in
    lib.optionalAttrs hostAuth.enabled (
      hostAgent.parts {
        inherit
          scope
          self
          config
          withPriorityClass
          agentName
          settings
          ;
        key = "hostAuth";
        inherit (hostAuth) image;
        hostDir = hostAuth.journalDirectory;
      }
    );

  monitor = hostAgent.monitor {
    enabled = config: config.hostAuth.enabled;
    key = "hostAuth";
    inherit agentName;
    alerts =
      scope:
      hostAgent.agentAlerts {
        inherit scope name;
        prefix = "LokiLogsHostAuth";
        service = "${agentName}-metrics";
        components = [
          "host_auth"
          "host_auth_recent"
          "loki"
        ];
        what = "host-auth";
      };
  };
}
