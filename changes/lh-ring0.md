+++
kind = "fixed"
+++
When a package warning uses a name declared in `meta.warnings` and also contains an invalid field (such as `option = "config.x"`), Kix now preserves the warning's `rule` name and reports only the invalid field. Previously, Kix also rejected the declared warning name as unknown and stripped `rule` from the error.
