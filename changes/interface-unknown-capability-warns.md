+++
kind = "changed"
library = ["kix.interface"]
+++
A consumer cluster no longer fails to build when its platform's interface file sets a cluster capability that the consumer's Kix does not know. Kix leaves the capability out and warns with `library.platformCapabilityUnknown`, which names the capability and the platform. Upgrade Kix in the consumer's project to the version the platform uses.
