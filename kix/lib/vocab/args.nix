# Merge a package's command-line arguments with the user's `extraArgs`
# (`kix.mergeArgs`), and read the values arguments give a flag
# (`kix.argValues`). Both read words through one flag matcher, which follows
# the call's `parser`.
{ lib }:

let
  inherit (import ../core/error.nix { inherit lib; }) fail failOf;
  reservations = import ./reservations.nix { inherit lib; };

  # Each parser is a base style ("gnu" or "go") with one change: the dashes
  # a "go" style word may start with, or how a name is normalized before
  # two names compare.
  parserStyles = {
    gnu = {
      gnu = true;
    };
    component-base = {
      gnu = true;
      normalize = builtins.replaceStrings [ "_" ] [ "-" ];
    };
    go = {
      gnu = false;
    };
    go-arg = {
      gnu = false;
      dashes = "-+";
    };
    paerser = {
      gnu = false;
      normalize = lib.toLower;
    };
  };

  argParsers = builtins.attrNames parserStyles;
  parserList = lib.concatMapStringsSep ", " (p: "\"${p}\"") argParsers;

  # Return how `parser` matches words to command-line flags, for
  # `kix.mergeArgs` and `kix.argValues`. `isAttrs` says the flags are the
  # keys of an attribute set, which name a flag without dashes, though a key
  # written with them still reaches the program.
  flagMatcher =
    { parser, isAttrs }:
    let
      style = parserStyles.${parser};
      dashes = style.dashes or "--?";
      normalize = style.normalize or lib.id;
      dashedName =
        word:
        let
          m = builtins.match "${dashes}([^-=][^=]*)(=.*)?" word;
        in
        if m == null then null else builtins.head m;
      gnuStyle = style.gnu;
      isShortName = name: !isAttrs && gnuStyle && builtins.match "-[^-]" name != null;
    in
    rec {
      # Return the name of the flag `word` sets, or null when the parser
      # reads it as a value.
      nameOf =
        word:
        let
          n =
            if isAttrs then
              builtins.head (builtins.match "-*(.*)" word)
            else if gnuStyle then
              builtins.head (lib.splitString "=" word)
            else
              dashedName word;
        in
        if n == null then null else normalize n;

      # Return the name of the flag that a word the package passes sets, or
      # null when it is a value. Under "gnu" and "component-base", a word
      # with one dash sets a one-letter flag.
      wordName =
        word:
        if isAttrs then
          nameOf word
        else if !lib.hasPrefix "-" word then
          null
        else if gnuStyle && builtins.match "-[^-].*" word != null then
          builtins.substring 0 2 word
        else
          nameOf word;

      # Return the name of a flag the package names in `names`, in
      # `families`, or to `kix.argValues`, or null when it has no leading
      # dash. A name without one would match no word the program reads as
      # that flag.
      declaredName = flag: if !isAttrs && !lib.hasPrefix "-" flag then null else nameOf flag;

      sets = name: word: nameOf word == name || (isShortName name && lib.hasPrefix name word);

      under =
        name: word:
        sets name word
        || (
          let
            n = nameOf word;
          in
          n != null && lib.hasPrefix "${name}." n
        );

      # Return the value that `word` carries for the flag `name` it sets,
      # or null when the value is the next word.
      attachedValue =
        name: word:
        let
          beforeEquals = builtins.stringLength (builtins.head (lib.splitString "=" word));
        in
        if isShortName name && word != name && !lib.hasPrefix "${name}=" word then
          builtins.substring 2 (-1) word
        else if beforeEquals < builtins.stringLength word then
          builtins.substring (beforeEquals + 1) (-1) word
        else
          null;
    };

  # Merge the package's command-line arguments with the user's `extraArgs`
  # and return the container's whole argument list. Refuse an `extraArgs`
  # that sets a flag the package owns.
  #
  # `parser` says how the program reads its flags, and every call states it:
  #
  # - "gnu" fits getopt, clap, pflag, and kingpin. A word sets a flag when
  #   it equals the flag or starts with `<flag>=`. A one-letter flag such as
  #   `-c` also matches a word with its value attached (`-c/etc/x`), and so
  #   also matches `-vmodule=x` when `-v` is owned.
  # - "component-base" fits a pflag program that starts through Kubernetes
  #   component-base (`cli.Run`), which sets `cliflag.WordSepNormalizeFunc`.
  #   It reads flags as "gnu" does and treats `_` and `-` in a name as the
  #   same character, so `--leader_elect` sets `--leader-elect`.
  # - "go" fits Go's `flag` package, which reads `-flag` and `--flag` as the
  #   same flag. A word sets the flag named by its text after one or two
  #   dashes and before any `=`.
  # - "go-arg" fits alexflint/go-arg, which reads flags as "go" does and
  #   accepts any number of leading dashes.
  # - "paerser" fits Traefik's flag parser, which reads flags as "go" does
  #   and ignores the letter case of the name.
  #
  # `args` lists what the package passes, in order, and the user's
  # `extraArgs` follow it. Each entry is one of:
  #
  # - A string. It is passed as written, and `extraArgs` may set the same
  #   flag again.
  # - `{ defaults = [ "--flag=value" ]; }`. Each word is passed unless
  #   `extraArgs` sets the same flag, for a program that refuses a flag
  #   given twice. Write each default as one word. Under "gnu" and
  #   "component-base", a default with one dash is a one-letter flag.
  # - `{ flags ? [ ]; names ? [ ]; families ? [ ]; reason; fix ? null; }`,
  #   or the same with `from` in place of `reason`. The package owns the
  #   flags in `flags`. They are passed as written, and `extraArgs` may not
  #   set them. Each item of `flags` is one word that names a flag, read as
  #   a default is, or a list such as `[ "--config" "/etc/app.yaml" ]`. The
  #   first word of a list names the flag, and the other words are its
  #   values. `names` reserves flags the package does not pass here, such as
  #   the short form of an owned flag or a flag the package does not
  #   support. `families` reserves a flag and every flag under it
  #   (`<flag>.<name>`), for a program that turns a feature on when any of
  #   its settings is set.
  #
  # A flag the package passes only under a condition is written twice in
  # its entry, as `flags = lib.optional <condition> "--flag=value"` and as
  # `names = [ "--flag" ]`. Without the name, `extraArgs` may set the flag
  # whenever the condition is false, and nothing reports it.
  #
  # The error names `option`, the instance option that holds `extraArgs`,
  # and the word the user wrote. It says the flag comes `from` somewhere, or
  # that the package does not accept it and why, when the entry gives a
  # `reason`. Without `fix`, the error tells the user to remove the flag
  # from `option`. Every error adds that `partsOverlays` can still change
  # the built resource. Set `id` to a change record id for the releases
  # after a package starts refusing a spelling it used to pass: on the call
  # for every entry, or on one entry (`{ names; reason; id; }`) for its
  # flags alone. An entry's `id`, when not null, takes precedence over the
  # call's.
  #
  # `extraArgs` is either a list of command-line words or an attribute set
  # of flags keyed by flag name, the form a VictoriaMetrics resource's
  # `extraArgs` takes. For an attribute set, `flags` and `defaults` are
  # attribute sets of flag values, a string entry is refused, keys match
  # once their leading dashes are removed, and order has no meaning.
  mergeArgs =
    {
      scope ? null,
      option ? "extraArgs",
      parser ? null,
      args ? [ ],
      id ? null,
    }:
    extraArgs:
    let
      scopeFail = failOf "mergeArgs" scope;
      isAttrs = builtins.isAttrs extraArgs;
      matcher = flagMatcher { inherit parser isAttrs; };
      written = if isAttrs then builtins.attrNames extraArgs else extraArgs;
      form = if isAttrs then "an attribute set" else "a list";
      keysOf = v: if builtins.isAttrs v then builtins.attrNames v else v;

      # Return what is wrong with the form of `entry`, or null.
      entryProblem =
        entry:
        let
          wrongForm =
            key:
            "passes `${key}` as ${if isAttrs then "a list" else "an attribute set"}, but ${option} is ${form}";
        in
        if builtins.isString entry then
          if isAttrs then "is a string, but ${option} is ${form}" else null
        else if !builtins.isAttrs entry then
          "has type ${builtins.typeOf entry}; expected a string or an attribute set"
        else if entry ? defaults then
          if builtins.attrNames entry != [ "defaults" ] then
            "sets attributes other than `defaults`"
          else if builtins.isAttrs entry.defaults != isAttrs then
            wrongForm "defaults"
          else
            null
        else
          let
            common = reservations.entryProblem [
              "flags"
              "names"
              "families"
            ] entry;
          in
          if common != null then
            common
          else if entry ? flags && builtins.isAttrs entry.flags != isAttrs then
            wrongForm "flags"
          else
            null;
      entryLines = builtins.concatMap (
        entry:
        let
          problem = entryProblem entry;
        in
        lib.optional (problem != null) (
          reservations.invalidEntry {
            helper = "mergeArgs";
            inherit entry problem;
            fix =
              if isAttrs then
                "Write each `args` entry as `{ defaults = { ... }; }`, or as an attribute set that sets either `from` or `reason` (never both) and only the optional attributes `flags` (an attribute set), `names`, `families`, `fix`, and `id`."
              else
                "Write each `args` entry as a flag string, `{ defaults = { ... }; }`, or an attribute set that sets either `from` or `reason` (never both) and only the optional attributes `flags` (a list), `names`, `families`, `fix`, and `id`.";
          }
        )
      ) args;

      groups = builtins.filter (e: builtins.isAttrs e && !(e ? defaults)) args;
      defaultWords = builtins.concatMap (e: keysOf e.defaults) (
        builtins.filter (e: builtins.isAttrs e && e ? defaults) args
      );

      # Return the word of an item of `flags` that names its flag. An item
      # is one word, or a list of the flag and its values.
      flagWord = item: if builtins.isList item then builtins.head item else item;
      flagItems = group: if isAttrs then builtins.attrNames (group.flags or { }) else group.flags or [ ];

      # Each flag or family a group reserves, with the group it belongs to.
      rulesOf =
        group:
        let
          rules =
            source: test: nameOf: flags:
            map (flag: {
              inherit
                group
                source
                test
                flag
                ;
              name = nameOf flag;
            }) flags;
        in
        rules "flags" matcher.sets matcher.wordName (
          map flagWord (builtins.filter (item: item != [ ]) (flagItems group))
        )
        ++ rules "names" matcher.sets matcher.declaredName (group.names or [ ])
        ++ rules "families" matcher.under matcher.declaredName (group.families or [ ]);
      allRules = builtins.concatMap rulesOf groups;

      authorLines =
        if parser == null then
          [
            {
              message = "kix.mergeArgs is missing `parser`, so Kix does not know how the program parses flags.";
              fix = "Set `parser` to one of: ${parserList}.";
            }
          ]
        else if !builtins.elem parser argParsers then
          [
            {
              message = "kix.mergeArgs does not support parser \"${toString parser}\", so Kix cannot check ${option}.";
              fix = "Set `parser` to one of: ${parserList}.";
            }
          ]
        else if entryLines != [ ] then
          entryLines
        else
          map (d: {
            message = "kix.mergeArgs cannot read \"${d}\" in `defaults` as a flag, so Kix cannot check ${option}.";
            fix = "Write each default as one string starting with `-` or `--`, such as \"--flag=value\" instead of separate \"--flag\" and \"value\" items.";
          }) (builtins.filter (d: matcher.wordName d == null) defaultWords)
          ++ lib.optional (builtins.any (group: builtins.elem [ ] (flagItems group)) groups) {
            message = "kix.mergeArgs received an empty list as an item of `flags`, so Kix cannot check ${option}.";
            fix = "Write a flag and its values in the list, such as `[ \"--config\" \"/etc/app.yaml\" ]`, or remove the list.";
          }
          ++ map (r: {
            message = "kix.mergeArgs cannot read \"${r.flag}\" in `${r.source}` as a flag under parser \"${parser}\", so Kix cannot check ${option}.";
            fix =
              if r.source == "flags" then
                "Write each item of `flags` as one string starting with `-` or `--` (such as \"--flag=value\"), or pass a flag and its values as a list (such as `[ \"--config\" \"/etc/app.yaml\" ]`)."
              else
                "Start each flag name in `${r.source}` with `-` or `--`, such as \"--leader-elect\".";
          }) (builtins.filter (r: r.name == null) allRules);

      # Each word the user wrote with the first rule it breaks.
      hits = builtins.concatMap (
        word:
        let
          rule = lib.findFirst (r: r.test r.name word) null allRules;
          inherit (rule) group;
        in
        lib.optional (rule != null) (
          reservations.refusal {
            inherit option;
            shown = [ "\"${word}\"" ];
            cause = reservations.causeOf group 1;
            fix = group.fix or null;
            id = if (group.id or null) != null then group.id else id;
          }
        )
      ) written;

      replaced = d: builtins.any (matcher.sets (matcher.wordName d)) written;
      # The words that the entries in `args` pass.
      words = builtins.concatMap (
        e:
        if builtins.isString e then
          [ e ]
        else if e ? defaults then
          builtins.filter (d: !replaced d) e.defaults
        else
          lib.concatMap lib.toList (e.flags or [ ])
      ) args;
      # Return the flags that the entries pass under `key`.
      flags = key: lib.foldl' (acc: e: acc // e.${key} or { }) { } args;
      result =
        if isAttrs then
          lib.filterAttrs (d: _: !replaced d) (flags "defaults") // extraArgs // flags "flags"
        else
          words ++ extraArgs;
    in
    if authorLines != [ ] then
      scopeFail authorLines
    else if hits != [ ] then
      scopeFail hits
    else
      builtins.seq scopeFail result;

  # Return the values `args` gives `flag`, one for each time it sets the
  # flag, matched as `kix.mergeArgs` matches under the same `parser`. A
  # value is the text after `=`, the text attached to a one-letter flag
  # under "gnu" or "component-base", or else the next word. Ask only for a
  # flag that takes a value, because the next word after a flag that takes
  # none is not its value. For an attribute set of flags, return the values
  # of the keys that name `flag`.
  #
  # Set `boolean = true` for a flag that takes no value, such as Go's
  # `flag.Bool`. A word that sets it with `=` gives the text after `=`, a
  # word without `=` gives "true", and the next word is never its value.
  # The last value is the one the program uses.
  argValues =
    {
      parser,
      boolean ? false,
    }:
    flag: args:
    let
      isAttrs = builtins.isAttrs args;
      matcher = flagMatcher { inherit parser isAttrs; };
      name = matcher.declaredName flag;
      afterEquals =
        word:
        let
          m = builtins.match "[^=]*=(.*)" word;
        in
        if m == null then "true" else builtins.head m;
      step =
        acc: word:
        let
          value = matcher.attachedValue name word;
        in
        if boolean then
          if matcher.sets name word then acc // { values = acc.values ++ [ (afterEquals word) ]; } else acc
        else if acc.takesNext then
          {
            takesNext = false;
            values = acc.values ++ [ word ];
          }
        else if !matcher.sets name word then
          acc
        else if value == null then
          acc // { takesNext = true; }
        else
          acc // { values = acc.values ++ [ value ]; };
    in
    if !builtins.elem parser argParsers then
      fail {
        message = "kix.argValues does not support parser \"${toString parser}\", so Kix cannot read flag \"${flag}\".";
        fix = "Set `parser` to one of: ${parserList}.";
      }
    else if name == null then
      fail {
        message = "kix.argValues cannot read \"${flag}\" as a flag under parser \"${parser}\".";
        fix = "Start the flag name with `-` or `--`, such as \"--namespaces\".";
      }
    else if isAttrs then
      builtins.attrValues (lib.filterAttrs (key: _: matcher.sets name key) args)
    else
      (lib.foldl' step {
        takesNext = false;
        values = [ ];
      } args).values;
in
{
  inherit mergeArgs argValues;
}
