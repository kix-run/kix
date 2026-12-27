+++
kind = "fixed"
+++
A package can return a list of resources as one of its parts. Until now, Kix left out a resource in such a list without a warning, or deployed it without its checks when another resource had it in `requires`. Kix now renders and checks every resource in the list, so a build can report problems in these resources that it did not report before.
