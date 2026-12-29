+++
kind = "fixed"
packages = ["experimental/infisical-operator"]
+++
`infisical-operator` now runs Infisical operator 0.11.23 instead of 0.11.22. An InfisicalPushSecret with `updatePolicy: None` no longer replaces a generated password in Infisical each time the operator restarts. If the InfisicalPushSecret does not set `updatePolicy`, the operator still replaces generated passwords that it created, so set `updatePolicy: None` to keep them. The first deploy after you upgrade replaces the operator pod once.
