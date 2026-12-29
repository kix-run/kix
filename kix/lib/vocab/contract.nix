# Build provider/consumer contract validators for `kix.contracts.*`.
{ lib }:

{
  # Build the field for a login a contract carries in `out.credentials`: a
  # Secret, or a secret instance, whose `out.keyRef` reads each of `keys`.
  # A provider Kix runs publishes its own Secret. A `kix.mkImport` names one
  # with `credentials = ref.<namespace>.<instance>`. The Secret must be in
  # the consumer's namespace, which the workload builder checks.
  credentialsField =
    {
      keys,
      required ? true,
    }:
    {
      inherit required keys;
      shape = "a secret (out.keyRef) with the keys ${lib.concatStringsSep " and " keys}, such as ref.<namespace>.<instance> naming a secret or secret-ref instance in the consumer's namespace";
      test =
        v:
        let
          out = if builtins.isAttrs v then v.out or { } else { };
          declared = out.keys or null;
        in
        builtins.isFunction (out.keyRef or null)
        && (!builtins.isList declared || lib.all (k: builtins.elem k declared) keys);
    };

  # Build a contract from a field table. Every contract has these parts and
  # no others.
  #
  # - `name`, `alias`, `fields`: as given. `alias` is the dependency name a
  #   consumer takes the contract under. A field without `required` is
  #   required. A field with `providerMayOmit = true` may be missing from a
  #   provider's `out` too, for a fact a provider may not know; its absence
  #   then means "unknown", which a consumer must treat apart from null.
  # - `check scope out`: validate that a provider's `root.out` defines every
  #   field in `fields` with the expected shape, apart from the fields a
  #   provider may omit, and return `out`. The error names the provider
  #   instance in `scope`.
  # - `problems out`: return the list of missing or malformed field messages
  #   for a consumer (requiring only fields with `required = true`, plus shape
  #   checks on optional fields when present).
  # - `assertions dep`: build the assertion list for a consumer dependency
  #   `dep`. Kix evaluates it for `deps.<name>.contract`, so an import that
  #   breaks the contract is refused also when the build reads nothing of it.
  # - `requireAs dependency scope dep`: validate `dep`, which the consumer in
  #   `scope` takes as dependency `dependency`, eagerly and return `dep`, or
  #   fail.
  # - `require scope dep`: `requireAs` for a dependency named `alias`.
  # - `helpers`: the functions and values this contract gives its consumers.
  # - `options`: the option set, or the function that builds one, that a
  #   consumer adds to its own options. Null when the contract has none.
  mkContract =
    {
      name,
      alias,
      here,
      fields,
      remedyNoun ? alias,
      extraProblems ? (_: [ ]),
      helpers ? { },
      options ? null,
    }:
    let
      problemsWith =
        all: out:
        builtins.concatMap (
          field:
          let
            f = fields.${field};
          in
          if !(out ? ${field}) then
            lib.optional (
              (all && !(f.providerMayOmit or false)) || f.required or true
            ) "${field} is missing (${f.shape})"
          else if !(f.test out.${field}) then
            [ "${field} is not ${f.shape}" ]
          else
            [ ]
        ) (builtins.attrNames fields)
        ++ extraProblems out;

      providerOf =
        dep:
        let
          meta = dep._meta or { };
        in
        if meta ? namespaceName && meta ? instanceName then
          "${meta.namespaceName}/${meta.instanceName}"
        else
          "the instance it resolved to";

      # Return the error, as `kix.fail` takes it, for a consumer whose
      # dependency `dep` breaks the contract. A consumer may take the
      # contract under any dependency name, so the text names the provider
      # and leaves the dependency to the record's `dependency` field, which
      # `deps.<name>.contract` and `requireAs` set.
      consumerError = dep: found: {
        message = "`out` from ${providerOf dep} does not satisfy the ${name} contract (${here}): ${lib.concatStringsSep "; " found}.";
        fix = "For a kix.mkImport provider, set the fields listed above in its `out = { ... };`. Otherwise, point this instance at a different ${remedyNoun} with `deps.<name> = ref.<namespace>.<instance>;`, or fix `root.out` in the provider package.";
      };

      # Validate a consumer dependency `dep` eagerly and return `dep`, or fail.
      # The error names `dep` as dependency `dependency`.
      requireNamed =
        dependency: scope: dep:
        let
          found = problemsWith false (dep.out or { });
        in
        if found == [ ] then dep else scope.fail ({ inherit dependency; } // consumerError dep found);
    in
    {
      inherit
        name
        alias
        fields
        helpers
        options
        ;

      requireAs = requireNamed;

      # Return the contract problems a consumer reports for `out`.
      problems = problemsWith false;

      # Validate that a provider's `root.out` satisfies every contract field,
      # and return `out`.
      check =
        scope: out:
        let
          found = problemsWith true out;
        in
        if found == [ ] then
          out
        else
          scope.fail {
            message = "`root.out` does not satisfy the ${name} contract (${here}): ${lib.concatStringsSep "; " found}.";
            fix = "If one of those fields comes from an option on this instance, fix that option in your cluster definition; otherwise fix `root.out` in the package.";
          };

      # Build dependency assertions for a consumer of `dep`.
      assertions =
        dep:
        let
          found = problemsWith false (dep.out or { });
        in
        lib.optional (found != [ ]) ({ assertion = false; } // consumerError dep found);

      # Like `requireAs`, for a consumer that takes the contract under its
      # alias.
      require = requireNamed alias;
    };
}
