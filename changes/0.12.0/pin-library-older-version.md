+++
kind = "fixed"
+++
When `kix upgrade` pins an input to a tag whose Kix library publishes no version, the error now tells you to check the input's URL in `flake.nix` and confirm that the tag is a Kix release. It also says the Kix library is older than 0.7 rather than 0.8.
