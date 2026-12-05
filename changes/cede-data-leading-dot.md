+++
kind = "fixed"
+++
Kix no longer fails the build when a workload reads an undeclared key from a `Secret` or `ConfigMap` that cedes a `data`, `binaryData`, or `stringData` path with a leading dot in `ownership.cede`, such as `.data` or `.stringData.token`. Previously, the build skipped missing-key validation only for paths without a leading dot, whereas `kix deploy`, drift checks, and the SOPS key check in `kix check` (`[K4586]`) already accepted both forms. Kix also no longer skips missing-key validation when a ceded field's name only starts with `data`, `binaryData`, or `stringData`, such as `dataset`.
