+++
kind = "changed"
library = ["kix.interface"]
+++
The interface file that a platform cluster writes for a consumer no longer names every namespace of the platform. `platformNamespaces` now lists only the ones that the consumer's own patterns match, so a consumer with `acme-*` does not learn what else the platform runs. What a consumer may deploy stays the same. An interface file from an earlier version still works. `kix status` reports it as out of date after the platform's next deploy, until you commit the new file to the consumer's repository.
