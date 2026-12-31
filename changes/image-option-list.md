+++
kind = "added"
cli = ["kix list image-options"]
+++
`kix list image-options <cluster>` lists each instance's image options with what sets them, such as a pin file or the package. It also shows the image each option would have without the instance's pins, and whether that version is newer or older. The command does not build the cluster, so it works while a check fails. `kix-image-sources.json` has the same new fields: `default` now includes the `digest`, and `comparedToDefault` compares the versions.
