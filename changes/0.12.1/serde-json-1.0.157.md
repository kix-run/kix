+++
kind = "security"
+++
Kix uses serde_json 1.0.157, which fixes RUSTSEC-2026-0650: a crafted JSON document could bypass serde_json's nesting limit and crash Kix by overflowing its stack. Kix parses JSON from bundles, from the cluster's API and from records, so a malicious bundle or API answer could stop a command or the operator. The update also fixes RUSTSEC-2026-0649, which does not reach Kix.
