+++
kind = "added"
library = ["kix.contracts.s3Bucket", "kix.endpoints"]
+++
`kix.contracts.s3Bucket.helpers.outside` returns what pods reach to use a bucket outside the cluster, as the `outside` list of `kix.operandPolicy`. For a bucket that comes from an instance's own settings, `kix.endpoints.outsideBucket` builds the entry from a host, a port, and a bucket name.
