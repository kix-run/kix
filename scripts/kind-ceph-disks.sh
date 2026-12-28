#!/usr/bin/env bash
# kind-ceph-disks.sh: give each node of a kind cluster one empty disk for Ceph.
#
# Rook takes no loop devices, unless a setting that is meant for its own
# tests allows them. This script serves three files as disks over iSCSI from
# this machine to itself, as Rook's tests do
# (https://github.com/rook/rook/blob/v1.21.5/tests/scripts/github-action-helper.sh).
# The kernel then has real SCSI disks. Each node sees its own one as
# /dev/disk/by-id/virtio-ceph-disk.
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
for i in "${!nodes[@]}"; do
  truncate -s 10G "$folder/$i.img"
  sudo targetcli /backstores/fileio create "ceph$i" "$folder/$i.img" 10G
  sudo targetcli "/iscsi/$target/tpg1/luns" create "/backstores/fileio/ceph$i"
done
sudo iscsiadm -m discovery -t sendtargets -p 127.0.0.1
sudo iscsiadm -m node -T "$target" -p 127.0.0.1 --login
sudo udevadm settle

# The node's own /dev was filled when kind created it, so add the disk.
mapfile -t disks < <(lsblk --nodeps --noheadings --output NAME,VENDOR,MODEL | awk '$2 ~ /LIO/ {print "/dev/" $1}' | sort)
[ "${#disks[@]}" -eq "${#nodes[@]}" ] || { echo "found ${#disks[@]} disks for ${#nodes[@]} nodes"; exit 1; }
for i in "${!nodes[@]}"; do
  node=${nodes[$i]} disk=${disks[$i]}
  ip=$(kubectl get node "$node" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
  number=$(lsblk --nodeps --noheadings --output MAJ:MIN "$disk" | tr -d ' ')
  # The node's name is not the name of its container.
  for c in $(docker ps --quiet --filter label=io.x-k8s.kind.role=worker); do
    [[ " $(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$c")" == *" $ip "* ]] || continue
    docker exec "$c" test -b "$disk" || docker exec "$c" mknod -m 660 "$disk" b "${number%:*}" "${number#*:}"
    docker exec "$c" mkdir -p /dev/disk/by-id
    docker exec "$c" ln -sf "$disk" /dev/disk/by-id/virtio-ceph-disk
    echo "$node uses $disk"
  done
done
sudo modprobe -a rbd ceph
