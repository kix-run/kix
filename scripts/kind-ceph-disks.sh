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
# Only for a machine that is thrown away, such as a GitHub-hosted runner. It
# installs packages with apt, and the disks stay until the machine is gone.
#
# usage: KUBECONFIG=<file> scripts/kind-ceph-disks.sh
set -euo pipefail

target=iqn.2026-02.run.kix:ceph
initiator=iqn.2026-02.run.kix:node
folder=${RUNNER_TEMP:-/var/tmp}/ceph-disks

sudo apt-get install -y -qq targetcli-fb open-iscsi >/dev/null
echo "InitiatorName=$initiator" | sudo tee /etc/iscsi/initiatorname.iscsi >/dev/null
sudo systemctl restart iscsid
mkdir -p "$folder"
sudo targetcli /iscsi create "$target"
sudo targetcli "/iscsi/$target/tpg1/acls" create "$initiator"
mapfile -t nodes < <(kubectl get nodes -o name -l '!node-role.kubernetes.io/control-plane' | sed 's|node/||' | sort)
for node in "${nodes[@]}"; do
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
sudo udevadm settle
for node in "${nodes[@]}"; do ls -l "/dev/disk/by-id/ceph-$node"; done
sudo modprobe -a rbd ceph
