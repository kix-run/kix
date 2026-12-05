+++
kind = "fixed"
+++
Before a deploy replaces a Service or a PriorityClass, it no longer rejects the new object just because the old one still holds its node ports or its `globalDefault: true` setting. The dry-run check runs without those fields, and the plan names them on the line for the replaced object. Kubernetes checks them when the deploy creates the new object.
