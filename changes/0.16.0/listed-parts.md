+++
kind = "silent"
+++
Kix now deploys and checks every resource in a list that a package returns as one of its parts. Until now, it left out such a resource without a warning, or deployed it without its checks when another resource had it in `requires`. If one of your own packages returns a list of resources, run `kix diff` or `kix plan` after the upgrade and look for objects you did not expect. The build can also report problems in these resources that it did not report before.
