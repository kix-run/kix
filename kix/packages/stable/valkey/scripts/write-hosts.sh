#!/bin/sh
# Init container: creates the /etc/hosts of the valkey and sentinel containers
# before they start. follow_peers in lib.sh says what the file is for.
set -eu
. /opt/valkey/lib.sh

touch "$HOSTS"
write_hosts "$(peer_hosts)"
