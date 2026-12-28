+++
kind = "security"
packages = ["experimental/metabase"]
cve = ["CVE-2026-114456"]
+++
`metabase` runs Metabase 0.66.3 instead of 0.66.1. It updates the Snowflake JDBC driver to 4.4.1, which fixes CVE-2026-114456, a flaw in the driver's browser login that lets an attacker make a login attempt fail. Metabase also no longer sends a stored SMTP password to a different mail server. When you change the SMTP host, port, security, or username in Metabase, you must enter the password again. If the password comes from `MB_EMAIL_SMTP_PASSWORD`, Metabase refuses the change, so set the other `MB_EMAIL_SMTP_*` variables through `env` as well. The release also fixes bugs, such as selecting unfolded JSON columns on joined tables. The first deploy after the upgrade stops the running pods and then starts new ones, so Metabase is unavailable until they are ready.
