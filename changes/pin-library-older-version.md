+++
kind = "fixed"
+++
When `kix upgrade` pins the Kix library to a tag whose library does not report its version, the error now says that library is older than 0.7 and asks you to check that the input's URL in flake.nix names the Kix repository and that the tag is a Kix release. It used to name 0.8, which was wrong: the Kix library has reported its version since 0.7.
