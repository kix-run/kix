+++
kind = "added"
library = ["kix.mergeGuarded"]
+++
Existing packages need no changes: plain path lists in `locked` still work as before. Package authors can now write a `locked` entry in `kix.mergeGuarded` as `{ path = [ ... ]; use = "<option>"; }`. If a user overrides that path, the error tells them to remove it and set `<option>` instead.
