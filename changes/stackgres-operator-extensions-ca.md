+++
kind = "silent"
packages = ["experimental/stackgres-operator"]
+++
StackGres 1.19.9 reads an extension repository or proxy only when it trusts the CA of its certificate, also when the repository URL sets `skipHostnameVerification=true`. If your repository has a certificate from a private CA, store the CA certificate in a Secret in the operator's namespace, and set `sgConfig.extensions.caCertificate` to the `name` and `key` of that Secret. The package mounts it in the operator Pod, and the operator copies it to each `SGCluster`. The default repository needs no change.
