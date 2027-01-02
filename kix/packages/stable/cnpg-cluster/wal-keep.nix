# How much WAL each instance keeps for a standby (PostgreSQL's
# `wal_keep_size`), for the Cluster and for the alert that depends on it.
{
  config,
  scope,
  lib,
  kix,
}:
let
  mib = 1024 * 1024;
  operatorDefault = 512;
  fromSpec = config.extraSpec.postgresql.parameters.wal_keep_size or null;
  # The volume that holds the WAL.
  volume = config.extraSpec.walStorage.size or config.storage.size;
  # PostgreSQL reads a number without a unit as megabytes.
  units = {
    kB = 1.0 / 1024;
    MB = 1;
    GB = 1024;
    TB = 1024 * 1024;
    "" = 1;
  };
  parsed = builtins.match "([0-9]+) *(kB|MB|GB|TB|)" (toString fromSpec);
  fromExtraSpec =
    if parsed == null then
      scope.fail {
        option = "extraSpec.postgresql.parameters.wal_keep_size";
        message = "wal_keep_size is \"${toString fromSpec}\", which is not a size that PostgreSQL reads.";
        fix = "Write a whole number and kB, MB, GB, or TB, such as \"2GB\", or set walKeepSize instead.";
      }
    else
      builtins.floor (lib.toInt (builtins.head parsed) * units.${lib.last parsed});
  derived = lib.max operatorDefault (lib.min 4096 (kix.parseQuantity "memory" volume / mib / 10));
in
rec {
  # Null leaves the parameter to the operator.
  parameter =
    if fromSpec != null && config.walKeepSize != null then
      scope.fail {
        option = "walKeepSize";
        message = "walKeepSize and extraSpec.postgresql.parameters.wal_keep_size are both set.";
        fix = "Keep one of them.";
      }
    else if fromSpec != null then
      null
    else if config.walKeepSize != null then
      kix.parseQuantity "memory" config.walKeepSize / mib
    # Only a standby needs kept WAL, and without a backup nothing waits for
    # an archive.
    else if config.instances > 1 && config.backup != null && derived != operatorDefault then
      derived
    else
      null;
  # What PostgreSQL keeps, in bytes.
  bytes =
    mib
    * (
      if parameter != null then
        parameter
      else if fromSpec != null then
        fromExtraSpec
      else
        operatorDefault
    );
}
