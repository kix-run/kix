# Helpers for the tests that read Kix's own .nix source line by line.
{ lib }:
rec {
  # Return every .nix file under `dir`, as paths.
  nixFiles =
    dir:
    lib.concatLists (
      lib.mapAttrsToList (
        name: type:
        if type == "directory" then
          nixFiles (dir + "/${name}")
        else if type == "regular" && lib.hasSuffix ".nix" name then
          [ (dir + "/${name}") ]
        else
          [ ]
      ) (builtins.readDir dir)
    );

  # Return true when `text` contains `needle`. Use this rather than
  # lib.hasInfix on whole source files: hasInfix matches `.*needle.*`, and
  # Nix's regex engine overflows its stack on a string of about 100 KB.
  contains = needle: text: builtins.length (builtins.split (lib.escapeRegex needle) text) > 1;

  # Return the code part of a line, without a trailing comment. A `#`
  # inside a string also ends the code part.
  code = line: builtins.head (lib.splitString "#" line);
}
