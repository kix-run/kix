+++
kind = "error"
id = "K7486"
library = ["kix.contracts.experimental.s3Bucket"]
remove-in = "0.16"
removed = true
+++
The S3 bucket contract is stable: read it as `kix.contracts.s3Bucket`. A stable package can now take an `s3Bucket` dependency, and the contract breaks only in a minor release. Its fields do not change, so `garage-bucket`, `ceph-object-bucket`, and every `kix.mkImport` that stands for a bucket keep working. A package that names `kix.contracts.experimental.s3Bucket` fails to build with an error that gives the new spelling. Write `kix.contracts.s3Bucket` instead. Cluster definitions do not name contracts, so they need no change.
