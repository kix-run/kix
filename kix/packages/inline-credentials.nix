# Find credentials written inline in the settings of a program.
#
# `secretKeys` maps each key that holds a credential, wherever it appears, to
# what to write instead. `secretKeysIn.<parent>` does so for keys directly under
# the setting `<parent>`. A key that holds a set of settings is no credential.
#
# Return "<path> (<what to write instead>)" for each one under `settings`,
# which the option `option` holds.
#
#   import ./inline-credentials.nix { inherit lib; } {
#     option = "modules";
#     secretKeys.password = "read it from a file with `password_file`";
#   } settings

{ lib }:
{
  option,
  secretKeys,
  secretKeysIn ? { },
}:
let
  walk =
    path: parent: v:
    if builtins.isAttrs v then
      lib.concatLists (
        lib.mapAttrsToList (
          k: child:
          let
            here = "${path}.${k}";
            remedy = secretKeysIn.${parent}.${k} or secretKeys.${k} or null;
          in
          if
            remedy != null
            && (builtins.isString child || builtins.isList child)
            && builtins.length (lib.toList child) > 0
            && child != ""
          then
            [ "${here} (${remedy})" ]
          else
            walk here k child
        ) v
      )
    else if builtins.isList v then
      lib.concatLists (lib.imap0 (i: walk "${path}[${toString i}]" parent) v)
    else
      [ ];
in
walk option ""
