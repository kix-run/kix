+++
kind = "fixed"
+++
When `kix deploy` or `kix rollback` stops before it starts its deployment record, for example because Kix cannot create a `PackageInstanceRevision`, the summary no longer says the record "is marked Failed". It now says that the run stopped before it applied anything, that the record was not started, and which record remains Active.
