+++
kind = "added"
library = ["scope.mkResource", "scope.mkClusterResource", "scope.mkCR", "kix.image.minorVersion"]
+++
A package can say that its software cannot go back to an older version. Set `dataVersion` on the object that runs the software, and a deploy or a rollback to a lower version stops until you pass `--accept-migrations`. The new `kix.image.minorVersion` returns the major and minor version of an image's tag, such as `"9.2"`, for software whose patch releases share a data format.
