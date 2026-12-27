+++
kind = "added"
library = ["kix.options.ingress"]
+++
Every package that uses `kix.expose` accepts `ingress.filters`, a list of Gateway API filters for one instance, such as a header change. Kix adds them to each HTTPRoute rule that routes to the application, and a filter replaces the package's own filter of the same type. The build fails when `ingress.filters` is set and Kix writes an Ingress for the instance, and when it lists two filters of a type that Gateway API accepts once in a rule.
