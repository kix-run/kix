# 2027-01-02 · `packages/experimental/zfs-localpv` · The node plugin mounts the folder with the ZFS keys writable.

`node.encrKeysDir` mounts a host folder at `/home/keys`, without
`readOnly`. So a cluster has to approve it as `write = true`. The driver
only needs to read the keys there. I have not seen it write.

Try `readOnly = true` on the mount, with an encrypted dataset: create a
volume, restart the node plugin, and delete the volume. If all of that
works, the approval can drop `write`. A definition that approves more
than it needs keeps working.
