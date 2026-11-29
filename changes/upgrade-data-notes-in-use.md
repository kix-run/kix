+++
kind = "fixed"
+++
`kix upgrade` no longer requires review or `kix upgrade --acknowledge` for behavior and stored-data changes that affect only packages the upgraded clusters do not install. Those changes still appear in the release notes, and stored-data changes in unused packages no longer block `kix deploy`. If the version of Kix you upgrade from cannot report which packages are installed, `kix upgrade` still requires review or acknowledgement. Upgrading from a prerelease (such as Kix 0.10.0-rc.6 to 0.10.0-rc.8 or 0.10.0) no longer repeats release notes from that prerelease or asks you to review or acknowledge them again, unless a note changed.
