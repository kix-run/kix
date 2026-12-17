# Ring 0 (`core/`) reads only its own files. A path that leaves the folder
# would make the sealer depend on the evaluation pipeline, the authoring
# surface, the vocabulary, the scorecard rules, or a plugin, so a change
# there would change an input of every resource.

{ lib, ... }:

let
  sourceLines = import ../source-lines.nix { inherit lib; };

  # Return "<file>:<line>" for each line of `file` whose code names a path
  # outside the folder the file is in.
  outsidePaths =
    file:
    lib.concatLists (
      lib.imap1 (
        n: line:
        lib.optional (lib.hasInfix "../" (sourceLines.code line)) "${baseNameOf (toString file)}:${toString n}"
      ) (lib.splitString "\n" (builtins.readFile file))
    );

  found = lib.concatMap outsidePaths (sourceLines.nixFiles ../../core);
in
{
  lib-core-ring-reads-only-core =
    found == [ ]
    || throw "core/ files name paths outside core/, at: ${builtins.concatStringsSep ", " found}";
}
