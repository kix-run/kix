+++
kind = "fixed"
+++
Kix now recognizes the API server's "may not change once set" error, such as when a Service changes to `clusterIP: None`, as a change to a field that cannot be updated. The preview reports it like other such fields.
