+++
kind = "added"
packages = ["harbor"]
+++
`harbor` connects over TLS to a Redis server whose `out.tls` is `true`, such as ElastiCache with encryption in transit. Before, the build refused such a server. Harbor checks the server's certificate against the public CAs, so for a certificate that a private CA signed, add that CA to the `caBundle` dependency.
