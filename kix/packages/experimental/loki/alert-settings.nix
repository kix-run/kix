# What the alert rules of the Loki packages derive from an instance's
# merged settings and options: thresholds, intervals, and the parts of the
# rules both packages write alike. ../loki/default.nix holds the
# package's documentation.
{ lib, kix }:
{
  scope,
  config,
  # The instance's config.yaml, after `settings` is merged.
  merged,
  onBucket,
}:
let
  # The alerts read these settings keys, so a value of the wrong type
  # fails here with the key's name rather than in a PromQL string.
  setting =
    path: default: check: expected:
    let
      v = lib.attrByPath path default merged;
    in
    if check v then
      v
    else
      scope.fail {
        option = "settings.${lib.concatStringsSep "." path}";
        message = "settings.${lib.concatStringsSep "." path} must be ${expected} (it is ${builtins.toJSON v}).";
      };
  isRatio = v: (builtins.isInt v || builtins.isFloat v) && v >= 0 && v <= 1;
  # Loki's default. At this share of the volume the ingester refuses
  # every push; 0 turns the refusal off.
  fullAt = setting [ "ingester" "wal" "disk_full_threshold" ] 0.9 isRatio "a number from 0 to 1";

  # Go durations in whole hours, minutes, and seconds, such as "10m"
  # or "1h30m", which is how Loki's settings write intervals.
  intervalSeconds =
    path: default:
    kix.durations.toSeconds (
      setting path default (
        v: builtins.isString v && builtins.match "([0-9]+[hms])+" v != null
      ) "a duration in hours, minutes, and seconds, such as \"10m\" or \"1h30m\""
    );
  compactionInterval = intervalSeconds [ "compactor" "compaction_interval" ] "10m";
  # Loki's default of 0 applies retention on every compaction run.
  retentionInterval =
    let
      r = intervalSeconds [ "compactor" "apply_retention_interval" ] "0s";
    in
    if r > 0 then r else compactionInterval;
  # One missed run does not fire; the hour covers a slow run.
  staleAfter =
    interval:
    if config.metrics.maxCompactionAge != null then
      config.metrics.maxCompactionAge
    else
      kix.durations.fromSeconds (lib.max (3 * 3600) (2 * interval + 3600));

  rulesOn = config.rules != { };
in
{
  inherit fullAt rulesOn;
  walEnabled = setting [ "ingester" "wal" "enabled" ] true builtins.isBool "true or false";
  nearlyFullAt = fullAt - 0.1;
  retentionEnabled = setting [
    "compactor"
    "retention_enabled"
  ] false builtins.isBool "true or false";

  percent = x: "${toString (builtins.floor (x * 100 + 0.5))}%";
  # With a bucket the volume holds no flushed chunks, so retention
  # frees little of it.
  diskAdvice =
    if onBucket then
      "Expand the PersistentVolumeClaim and check whether chunk flushes to the bucket are failing (LokiChunkFlushFailing). With S3 storage, the volume holds only the write-ahead log and working index files, so shortening retention frees little space."
    else
      "Shorten retention.period or retention.streams, or expand the PersistentVolumeClaim.";

  compactionAge = staleAfter compactionInterval;
  retentionAge = staleAfter retentionInterval;

  # Return an expression that holds while `counter` has counted no success
  # for `age` on a target that was scraped `age` ago and is up now. Loki
  # creates a status="success" series at its first success. `sel` selects
  # the targets, and `labels` names the instance.
  noSuccessFor =
    {
      sel,
      labels,
    }:
    counter: age:
    let
      list = lib.concatStringsSep ", " labels;
      by = "by (${list})";
      on = "on (${list})";
    in
    "(max ${by} (up{${sel}} offset ${age}) and ${on} max ${by} (up{${sel}} == 1)) unless ${on} (sum ${by} (increase(${counter}{${sel},status=\"success\"}[${age}])) > 0)";

  # Return the expressions of the two chunk flush alerts. Loki keeps a chunk
  # whose flush failed in memory and in the write-ahead log, and tries again
  # until the store takes it, so a short outage of the store loses nothing.
  #   mostFail  holds while more than half of the flushes fail.
  #   anyFails  holds while any flush fails. Loki waits at most a minute
  #             between tries, and a try ends after `ingester.flush_op_timeout`
  #             (10 minutes by default), so a chunk that the store always
  #             refuses fails in every window.
  # A failure stays in the window for 15 minutes, so a single outage fires
  # an alert only when it lasts longer than the alert's `for` less 15 minutes.
  chunkFlush =
    { sel, by }:
    let
      last = counter: "sum ${by} (increase(${counter}{${sel}}[15m]))";
      failed = last "loki_ingester_chunks_flush_failures_total";
    in
    {
      mostFail = "${failed} / ${last "loki_ingester_chunks_flush_requests_total"} > 0.5";
      anyFails = "${failed} > 0";
    };

  # The ruler's own failures, with `rules` set. Loki labels the ruler's
  # metrics with the tenant: `user` on the rule and notifier metrics,
  # `tenant` on the remote-write ones.
  sendsAlerts = rulesOn && merged ? ruler.alertmanager_url;
  writesRemote = rulesOn && (merged.ruler.remote_write.enabled or false) == true;
}
