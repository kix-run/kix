+++
kind = "fixed"
+++
`kix upgrade` no longer requires review or `kix upgrade --acknowledge` for behavior and stored-data changes that apply only to packages none of the upgraded clusters install. Those changes still appear in the release notes without blocking `kix deploy`. When the version of Kix before the upgrade cannot report which packages are installed, `kix upgrade` still requires review or acknowledgement for them. Upgrading from a prerelease, such as Kix 0.10.0-rc.6 to 0.10.0-rc.8 or 0.10.0, no longer repeats changes the starting prerelease already shipped, unless a change was edited since.
