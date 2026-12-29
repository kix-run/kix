+++
kind = "fixed"
packages = ["experimental/infisical-operator"]
+++
`infisical-operator` now runs Infisical operator 0.11.23 instead of 0.11.22. An InfisicalPushSecret with `updatePolicy: None` no longer replaces a generated password in Infisical when the operator restarts, when `resyncInterval` passes, or when the source Secret changes. The operator still creates keys that are missing from Infisical. If the InfisicalPushSecret does not set `updatePolicy`, the operator still replaces generated passwords that it created, so set `updatePolicy: None` to keep them. With `None`, changes to the source Secret also stop reaching keys that already exist in Infisical. The first deploy after you upgrade replaces the operator pod once.
