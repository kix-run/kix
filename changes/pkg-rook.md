+++
kind = "added"
packages = [
  "experimental/ceph-block-pool",
  "experimental/ceph-cluster",
  "experimental/ceph-filesystem",
  "experimental/ceph-object-bucket",
  "experimental/ceph-object-store",
  "experimental/rook-ceph-operator",
]
+++
Six experimental packages run Ceph storage with Rook v1.21.5 and Ceph v19.2, v20.2, or v21.2. `rook-ceph-operator` runs the operator and the Ceph CSI drivers, and `ceph-cluster` runs a Ceph cluster on the disks you name for each node or on block volumes from an existing StorageClass. `ceph-block-pool` adds StorageClasses for ReadWriteOnce volumes, `ceph-filesystem` adds StorageClasses for ReadWriteMany volumes, and `ceph-object-store` serves S3. `ceph-object-bucket` gives an application a bucket and a key through the `s3Bucket` contract.