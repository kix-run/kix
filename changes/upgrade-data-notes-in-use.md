+++
kind = "fixed"
+++
`kix upgrade` now asks you to acknowledge a change to stored data only when it can reach your clusters. A change that names only packages your upgraded clusters do not install is still listed in the release notes, but no longer blocks `kix deploy` or asks for a review. An upgrade from a prerelease, such as 0.10.0-rc.6 to 0.10.0-rc.8 or to 0.10.0, no longer lists the changes that prerelease already shipped.
