+++
kind = "fixed"
+++
The Kix operator now refuses to deploy a cluster under a new name when Kix 0.6 deployed the same definition as `cluster`, as `kix plan` and `kix deploy` do. Before, the operator started a second deploy history and kept both builds in place. Records of a deploy under the new name that never finished no longer turn this check off.
