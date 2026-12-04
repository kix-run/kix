# Tests for `splitOutsideBrackets` in core/util.nix, which reads
# `kix.run/cede-fields` as the CLI does: a comma inside a list selector or a
# quoted value does not split the path.

{ lib, ... }:

let
  util = import ../../core/util.nix { inherit lib; };
  split = util.splitOutsideBrackets;
in
{
  util-split-outside-brackets-keeps-selectors =
    split ''spec.ports[port=53,protocol="UDP"],data'' == [
      ''spec.ports[port=53,protocol="UDP"]''
      "data"
    ]
    || throw "selector: ${builtins.toJSON (split ''spec.ports[port=53,protocol="UDP"],data'')}";

  # A selector field named `data` gives no piece that starts with `data`, so
  # the key checks do not treat the object as ceding its data.
  util-split-outside-brackets-no-data-piece =
    split ''spec.items[name="a",data=1]'' == [ ''spec.items[name="a",data=1]'' ]
    || throw "inner data: ${builtins.toJSON (split ''spec.items[name="a",data=1]'')}";

  util-split-outside-brackets-quotes =
    split ''a[x="b,]\"c"],d'' == [
      ''a[x="b,]\"c"]''
      "d"
    ]
    || throw "quotes: ${builtins.toJSON (split ''a[x="b,]\"c"],d'')}";

  util-split-outside-brackets-plain =
    split "spec.versions,webhooks[*].rules" == [
      "spec.versions"
      "webhooks[*].rules"
    ];
}
