#!/bin/sh
# The steps of the backup and of the restore, one container each:
#
#   save      (image of OpenBao)  takes a Raft snapshot through any pod.
#   upload    (image of rclone)   writes it to the bucket, named by the time.
#   download  (image of rclone)   fetches the backup that $SNAPSHOT names.
#   restore   (image of OpenBao)  gives it to the active pod, which replaces
#                                 everything OpenBao holds.
set -eu

file=/snapshot/raft.snap

login() {
  BAO_TOKEN=$(bao write -field=token auth/kubernetes/login role="$ROLE" jwt=@"$TOKEN_FILE")
  export BAO_TOKEN
}

case "$1" in
  save)
    login
    # `bao` fails here when the snapshot is incomplete.
    bao operator raft snapshot save "$file"
    ;;
  upload)
    target=$BUCKET_PATH/$(date -u +%Y-%m-%dT%H-%M-%SZ).snap
    rclone copyto --s3-no-check-bucket "$file" "bucket:$target"
    echo "backup: wrote $(wc -c < "$file") bytes to $target"
    ;;
  download)
    if [ -z "$SNAPSHOT" ]; then
      echo "restore: SNAPSHOT names no backup. Set it to one of these:"
      rclone lsf "bucket:$BUCKET_PATH" | sort
      exit
    fi
    rclone copyto "bucket:$BUCKET_PATH/$SNAPSHOT" "$file"
    ;;
  restore)
    if [ -z "$SNAPSHOT" ]; then
      echo "restore: SNAPSHOT names no backup, so NOTHING was restored. The log of the container \"download\" lists the backups."
      exit
    fi
    login
    # Only the active pod takes a restore; the others answer with a redirect
    # that `bao` does not follow.
    BAO_ADDR=$(bao read -field=leader_address sys/leader)
    export BAO_ADDR
    # Without -force OpenBao refuses a snapshot of another cluster, and after
    # the loss of all volumes this is a new one.
    bao operator raft snapshot restore -force "$file"
    echo "restore: $BAO_ADDR took $SNAPSHOT. NOT FINISHED: restart every OpenBao pod now. Until then the others answer from their old data."
    ;;
  *)
    echo "backup.sh: unknown step $1" >&2
    exit 1
    ;;
esac
