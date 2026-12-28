#!/usr/bin/env bash
# kind-ceph-disks.sh: give each node of a kind cluster one empty disk for Ceph.
#
# Rook takes no loop devices, unless a setting that is meant for its own
# tests allows them. This script serves three files as disks over iSCSI from
# this machine to itself, as Rook's tests do
# (https://github.com/rook/rook/blob/v1.21.5/tests/scripts/github-action-helper.sh).
# The kernel then has real SCSI disks. The disk of the node `node-a` is
# /dev/disk/by-id/ceph-node-a.
#
# The kind config must mount the machine's /dev and /run/udev into the
# nodes. Ceph asks udev about each disk, and kind runs no udev of its own.
#
# It runs only on a GitHub-hosted runner, which is thrown away after the job.
# It installs packages, loads kernel modules, and adds disks and udev rules to
# the machine, and removes none of them.
#
# usage: KUBECONFIG=<file> scripts/kind-ceph-disks.sh
set -euo pipefail

if [ "${GITHUB_ACTIONS:-}" != true ] || [ "${RUNNER_ENVIRONMENT:-}" != github-hosted ]; then
  echo "kind-ceph-disks.sh changes the kernel's disks and modules, so it runs only on a GitHub-hosted runner." >&2
  exit 1
fi

target=iqn.2026-02.run.kix:ceph
initiator=iqn.2026-02.run.kix:node
folder=${RUNNER_TEMP:-/var/tmp}/ceph-disks

sudo apt-get update -qq
sudo apt-get install -y -qq targetcli-fb open-iscsi >/dev/null
modules=(target_core_file iscsi_target_mod iscsi_tcp rbd ceph)
sudo modprobe -a "${modules[@]}" || {
  sudo apt-get install -y -qq "linux-modules-extra-$(uname -r)" >/dev/null
  sudo modprobe -a "${modules[@]}"
}
echo "InitiatorName=$initiator" | sudo tee /etc/iscsi/initiatorname.iscsi >/dev/null
sudo systemctl restart iscsid
mkdir -p "$folder"
sudo targetcli /iscsi create "$target"
sudo targetcli "/iscsi/$target/tpg1/acls" create "$initiator"
mapfile -t nodes < <(kubectl get nodes -o name -l '!node-role.kubernetes.io/control-plane' | sed 's|node/||' | sort)
disks=()
for node in "${nodes[@]}"; do for i in 1 2 3 4; do if [ "$i" = 1 ] || [ "$node" = node-a ]; then disks+=("$node-$i"); fi; done; done
for node in "${disks[@]}"; do
  truncate -s 10G "$folder/$node.img"
  # The disk's model is the name given here.
  sudo targetcli /backstores/fileio create "ceph-$node" "$folder/$node.img" 10G
  sudo targetcli "/iscsi/$target/tpg1/luns" create "/backstores/fileio/ceph-$node"
  echo "SUBSYSTEM==\"block\", ENV{DEVTYPE}==\"disk\", ATTRS{model}==\"ceph-$node*\", SYMLINK+=\"disk/by-id/ceph-$node\"" \
    | sudo tee -a /etc/udev/rules.d/99-kind-ceph.rules
done
sudo udevadm control --reload
sudo iscsiadm -m discovery -t sendtargets -p 127.0.0.1
sudo iscsiadm -m node -T "$target" -p 127.0.0.1 --login
# The login returns before the kernel has made the disks.
for node in "${disks[@]}"; do
  sudo udevadm wait --timeout=60 --settle "/dev/disk/by-id/ceph-$node"
done
for node in "${nodes[@]}"; do
  # The provider ID of a kind node ends with the name of its container.
  container=$(kubectl get node "$node" -o jsonpath='{.spec.providerID}')
  container=${container##*/}
  # kind makes /sys read-only in its nodes. The kernel attaches a block volume
  # when the CSI driver on the node writes to /sys/bus/rbd.
  docker exec "$container" mount -o remount,rw /sys
  # The nodes share this machine's /dev. Rook's list of devices for a node
  # decides only which empty disks the node prepares. Afterwards Rook reports
  # every Ceph disk the node can see, and could start two OSDs on one node.
  # So each node sees /dev/null in place of the other nodes' disks.
  for other in "${disks[@]}"; do
    [ "${other%-*}" = "$node" ] && continue
    docker exec "$container" mount --bind /dev/null "$(readlink -f "/dev/disk/by-id/ceph-$other")"
  done
done
