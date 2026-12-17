# Build a container's `env` list (`kix.mkEnvVars`) and merge a package's
# variables with the user's `env` option (`kix.mergeEnv`).
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail failOf;
  reservations = import ./reservations.nix { inherit lib; };

  # Return the names `$(NAME)` references in an env value, skipping the
  # `$$` escape, as Kubernetes reads them.
  envRefs =
    value:
    if !builtins.isString value then
      [ ]
    else
      lib.concatMap (
        m: if builtins.isList m && builtins.head m != null then [ (builtins.head m) ] else [ ]
      ) (builtins.split "[$][$]|[$][(]([^)]*)[)]" (builtins.unsafeDiscardStringContext value));

  # Order env names by name, except that a variable whose value refers to
  # another one with `$(NAME)` waits until that one is listed, because
  # Kubernetes expands a reference only to a variable earlier in the list.
  # Each step takes the first name whose references are listed, so a set
  # that name order already serves keeps name order. Fail when variables
  # refer to each other in a cycle, a variable referring to itself
  # included, because no order expands every reference in a cycle.
  envOrder =
    attrs:
    let
      depsOf = name: builtins.filter (d: attrs ? ${d}) (envRefs attrs.${name});
      # Return the names reachable from `name` through references.
      reach =
        seen: name:
        builtins.foldl' (acc: d: if builtins.elem d acc then acc else reach (acc ++ [ d ]) d) seen (
          depsOf name
        );
      inCycle = name: builtins.elem name (reach [ ] name);
      step =
        done: rest:
        if rest == [ ] then
          done
        else
          let
            ready = lib.findFirst (n: builtins.all (d: builtins.elem d done) (depsOf n)) null rest;
            cycle = builtins.filter inCycle rest;
          in
          if ready == null then
            fail {
              id = "K7105";
              message = "Circular $(NAME) environment variable reference: ${lib.concatStringsSep ", " cycle}. Kubernetes expands $(NAME) only when NAME appears earlier in the container's env list, so a cycle leaves $(NAME) as literal text. Kix stopped the build.";
              fix = "Remove a $(NAME) reference to break the cycle. To keep the literal text $(NAME), write $$(NAME).";
            }
          else
            step (done ++ [ ready ]) (lib.remove ready rest);
    in
    step [ ] (builtins.attrNames attrs);

  # Convert an attrset of environment variables into a Kubernetes `env` list,
  # dropping null entries. Each value may be a string or a `valueFrom` attrset
  # (such as `secret.out.keyRef "password"`), which preserves its dependency
  # context so the workload is ordered after the referenced resource. The list
  # is in name order, except that a value using `$(NAME)` comes after `NAME`.
  mkEnvVars =
    attrs:
    let
      set = lib.filterAttrs (_: v: v != null) attrs;
    in
    map (
      name:
      let
        value = set.${name};
      in
      if !builtins.isAttrs value || value ? outPath || value ? __toString then
        { inherit name value; }
      else if value ? valueFrom then
        value // { inherit name; }
      else
        fail {
          message = "kix.mkEnvVars: ${name} is an attrset with no `valueFrom`, which would render as an env var whose value is an object. Got: ${builtins.toJSON (builtins.attrNames value)}";
          fix = "Pass a string, or a source such as `secret.out.keyRef \"key\"`.";
        }
    ) (envOrder set);

  # Merge package `defaults`, user `env` (`kix.options.env`), and package-owned
  # variables into an attrset for `kix.mkEnvVars`.
  #
  # Each entry in `owned` has `{ vars ? { }; names ? [ ]; from; fix ? null; id ? null; }`
  # or the same with `reason` in place of `from`. `vars` are added to the
  # result, while `names` reserves variables delivered via `envFrom` or
  # refused outright. Throws if `env` defines any key in `vars` or `names`
  # (even as null). The error names `option`, the instance option that
  # holds `env`. It says a variable comes `from` somewhere, or that the
  # package does not accept it and why, when the entry gives a `reason`.
  # Without `fix`, the error tells the user to remove the variable from
  # `option`. An entry's `id` starts the refusals of its variables.
  mergeEnv =
    {
      scope ? null,
      option ? "env",
      owned ? [ ],
      defaults ? { },
    }:
    env:
    let
      scopeFail = failOf "mergeEnv" scope;

      entryLines = builtins.concatMap (
        entry:
        let
          problem =
            if builtins.isAttrs entry then
              reservations.entryProblem [ "vars" "names" ] entry
            else
              "has type ${builtins.typeOf entry} instead of an attribute set";
        in
        lib.optional (problem != null) (
          reservations.invalidEntry {
            helper = "mergeEnv";
            inherit entry problem;
            fix = "Write each `owned` entry as an attribute set that sets either `from` or `reason` (never both) and only the optional attributes `vars`, `names`, `fix`, and `id`.";
          }
          # Earlier releases did not check entries, so the refusal carries
          # the change record's id.
          // {
            id = "K1058";
          }
        )
      ) owned;

      hits =
        entry:
        builtins.filter (n: env ? ${n}) (builtins.attrNames (entry.vars or { }) ++ entry.names or [ ]);
      lines = builtins.concatMap (
        entry:
        let
          h = hits entry;
        in
        lib.optional (h != [ ]) (
          reservations.refusal {
            inherit option;
            shown = h;
            cause = reservations.causeOf entry (builtins.length h);
            fix = entry.fix or null;
            id = entry.id or null;
          }
        )
      ) owned;
    in
    if entryLines != [ ] then
      scopeFail entryLines
    else if lines != [ ] then
      scopeFail lines
    else
      builtins.seq scopeFail (
        defaults // env // lib.foldl' (acc: entry: acc // entry.vars or { }) { } owned
      );
in
{
  inherit envOrder mkEnvVars mergeEnv;
}
