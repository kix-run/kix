# A path in a `locked` list of kix.mergeGuarded is text, such as
# "spec.replicas". A list of names is only for a name with a dot in it, such
# as a label. This test reads the packages, contracts, and modules line by
# line, as nixfmt formats them, and names each list of plain words.

{ lib, ... }:

let
  roots = [
    ../../../packages
    ../../../contracts
    ../../../modules
  ];

  inherit (import ../source-lines.nix { inherit lib; }) nixFiles code;

  indentOf = line: builtins.stringLength (builtins.head (builtins.match "( *).*" line));
  matches = regex: line: builtins.match regex line != null;

  word = "\"[A-Za-z0-9_-]+\"";
  # A binding that holds locked paths: `locked`, `lockedPaths`, `driverLocked`.
  opensLock = matches " *[A-Za-z]*[lL]ocked[A-Za-z]* =.*";
  # A path on one line: `[ "a" ]`, `path = [ "a" "b" ];`, or
  # `++ lib.optional x [ "a" ]`.
  inlinePath = matches " *(path = |.*lib\\.optional [^\"+]*)?\\[( ${word})+ ](;|\\))*";
  # The first line of a path over several lines.
  opensPath = matches " *(path = |.*lib\\.optional [^\"+]*)?\\[";
  # The `[` of a list of paths rather than of one path.
  opensList = matches ".*(=|\\)|\\+\\+|then|else|in)";

  # Return the numbers of the lines in `text` where a locked path starts that
  # is a list of plain words.
  listPaths =
    text:
    let
      lines = map (l: lib.removeSuffix " " (code l)) (lib.splitString "\n" text);
      at = builtins.elemAt lines;
      count = builtins.length lines;
      # Return the number of the first line from `n` on that is not a word.
      afterWords = n: if n < count && matches " *${word}" (at n) then afterWords (n + 1) else n;
      isListPath =
        n:
        inlinePath (at n)
        || (
          opensPath (at n)
          && !(matches " *\\[" (at n) && n > 0 && opensList (at (n - 1)))
          && afterWords (n + 1) > n + 1
          && matches " *](;|\\))*" (at (afterWords (n + 1)))
        );
      step =
        state: n:
        let
          line = at n;
          lock =
            if state.lock != null then
              state.lock
            else if opensLock line then
              indentOf line
            else
              null;
          ends =
            lock != null
            && lib.hasSuffix ";" line
            && indentOf line <= lock + 2
            && !(matches " *(path|use) = .*" line);
        in
        {
          lock = if ends then null else lock;
          found = state.found ++ lib.optional (lock != null && isListPath n) (n + 1);
        };
    in
    (lib.foldl' step {
      lock = null;
      found = [ ];
    } (lib.range 0 (count - 1))).found;

  offenders = lib.concatMap (
    file: map (n: "${toString file}:${toString n}") (listPaths (builtins.readFile file))
  ) (lib.concatMap nixFiles roots);

  sample = ''
    locked = [
      "a.b"
      [
        "a"
        "b"
      ]
      [
        "metadata"
        "app.kubernetes.io/name"
      ]
      {
        path = [ "c" ];
        use = "c";
      }
    ]
    ++ lib.optional x [
      "d"
      "e"
    ]
    ++ map (k: "f.${"$"}{k}") [
      "g"
      "h"
    ];
    locked = lib.optional x "auth" ++ [ "url" ];
    other = [
      [ "i" ]
    ];
  '';
in
{
  locked-paths-as-text =
    offenders == [ ]
    || throw "write each locked path as text, such as \"spec.replicas\", at: ${builtins.concatStringsSep ", " offenders}";

  locked-paths-as-text-sample =
    listPaths sample == [
      3
      12
      16
    ]
    || throw "found list paths at lines ${builtins.toJSON (listPaths sample)}";
}
