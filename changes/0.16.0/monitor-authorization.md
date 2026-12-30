+++
kind = "added"
library = ["kix.monitor"]
+++
`kix.monitor` takes `authorization`, for an application whose metrics path needs a token. `{ credentials = { name; key; }; }` names a Secret in the application's namespace, and Prometheus sends its value as a bearer token.
