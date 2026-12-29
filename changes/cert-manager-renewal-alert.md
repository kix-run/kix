+++
kind = "fixed"
packages = ["experimental/cert-manager"]
+++

`CertManagerCertificateRenewalOverdue` no longer fires for a certificate that was never issued. `CertManagerCertificateNotReady` reports that one.
