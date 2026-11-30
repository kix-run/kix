+++
kind = "security"
packages = ["experimental/plausible"]
cve = ["GHSA-g297-gc38-5wjr"]
workaround = "Set the plausible options image.tag to v3.2.2 and image.digest to sha256:f92a0d7f608187ae6163fb9a033281d0a0c1d4fcb895205676432eff82c9aec4."
+++
`plausible` now runs Plausible Community Edition v3.2.2 instead of v3.2.1. v3.2.2 fixes GHSA-g297-gc38-5wjr, a remote code execution flaw: the Plugins API accepted pagination cursors without checking them, so anyone with a Plugins API token could send a forged cursor and run code in the Plausible pod. Site owners, admins, and editors can create such tokens, and so can anyone who signs up when registration is open. v3.2.2 signs the cursors and refuses unsigned ones, so a Plugins API client that holds a cursor from v3.2.1, such as the WordPress plugin, starts again from the first page. It also stops showing pending invitation ids to editors in the site's people settings. The first deploy after you upgrade restarts the Plausible pod once, and events sent while it starts are lost. v3.2.2 adds no database migration, so going back to v3.2.1 works.
