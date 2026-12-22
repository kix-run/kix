+++
kind = "changed"
packages = ["experimental/cert-manager"]
+++
cert-manager v1.22.0, which `cert-manager` now deploys, issues a Certificate again as soon as its `nameConstraints` change. v1.21.3 waited for the next renewal, so a Certificate whose `nameConstraints` changed since it was last issued is issued again after the upgrade. A Certificate that an Ingress or Gateway creates can also be issued again once after the upgrade, if its DNS names contain duplicates or its `cert-manager.io/alt-names` annotation has a space after a comma. A Certificate now becomes not Ready when it expires. v1.21.3 could leave an expired Certificate Ready, so the `CertManagerCertificateNotReady` alert can now fire for Certificates it missed before. An ACME issuer can set `renewalInformationSource`, and a DNS-01 solver can set its own `nameservers`.
