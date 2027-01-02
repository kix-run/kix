+++
kind = "changed"
packages = ["cnpg-cluster"]
+++
The alert `CNPGStandbysNotStreaming` now says how to recognise a standby that restores one WAL file again and again, and what to do. CloudNativePG 1.30.2 to 1.31.0 can leave a former primary in that state when the primary moves twice within a few minutes and the last one is lost and comes back soon. To avoid it, wait five minutes after a switch of the primary before you restart another node.
