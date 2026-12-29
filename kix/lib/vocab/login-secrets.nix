# Create the Secrets of one login that is needed in two namespaces
# (`kix.loginSecrets`): beside the application, which reads the username and
# the password, and beside the server, where an operator or a Job reads the
# password to create the user.
{ lib }:

let
  inherit ((import ../../contracts { inherit lib; }).secret.helpers) use;
  basicAuth = "kubernetes.io/basic-auth";
  secretMeta = {
    classification = "credential";
    rotationPolicy = "manual";
  };
in
{
  # The scope of the package, whose namespace is the application's.
  scope,
  # The scope of the server's namespace, from `scope.forService`.
  serverScope,
  # The dependency `password`, or null when it is not set, which is refused.
  # When Kix fills its Secret from a SOPS file, Kix renders both Secrets from
  # that file, and the deploy writes every key of the file into both.
  # Otherwise the user writes both, and the dependency is the application's
  # Secret.
  password,
  user,
  # Labels of the Secrets that Kix renders.
  labels,
  # More keys of the application's Secret, such as `database` and `host`. A
  # Secret that the user writes does not declare them.
  values ? { },
  # Keys that the scorecard counts as public (`scope.mkSecret`).
  plainKeys ? [ ],
  # The Secret beside the server: `name`, `readBy` (what reads the password
  # there, for the error text), and optionally `type` and more `labels`. One of
  # type kubernetes.io/basic-auth also holds the username.
  serverSecret,
}:
let
  checked =
    if password == null then
      scope.fail {
        dependency = "password";
        message = "This instance has no `password` dependency, so \"${user}\" would have no password.";
        fix = "Add an instance of packages.secret to namespace ${scope.namespaceName}, with `source` set to a SOPS file that holds only the key `password`, and keys = [ \"password\" ]. Then set deps.password = ref.${scope.namespaceName}.<that instance> on this instance.";
      }
    else
      use {
        inherit scope;
        arg = "password";
        dep = password;
        keys = [ "password" ];
      };
  sops = checked.out.sops or null;
  instance = "${password._meta.namespaceName or "?"}/${password._meta.instanceName or "?"}";

  type = serverSecret.type or "Opaque";
  extraLabels = serverSecret.labels or { };
  withUsername = type == basicAuth;
  serverKeys = lib.optional withUsername "username" ++ [ "password" ];
  serverSecretText = lib.concatStrings [
    "\"${serverSecret.name}\" in namespace ${serverScope.namespaceName}, "
    (lib.optionalString withUsername "of type ${basicAuth}, with the key `username` set to \"${user}\", and ")
    "with the same password under the key `password`"
    (lib.concatStrings (
      lib.mapAttrsToList (key: value: " and the label ${key}: \"${value}\"") extraLabels
    ))
  ];

  complete =
    if sops != null || builtins.elem "username" (checked.out.keys or [ ]) then
      checked
    else
      scope.fail {
        dependency = "password";
        message = "The Secret \"${checked.out.name}\" (instance ${instance}) has no `username` key, and the application reads its username from that Secret.";
        fix = "Put the password in a packages.secret with a SOPS `source` that holds only `password`, and Kix adds the username for you. To keep this Secret instead, do both of these: (1) Add the key `username` with the value \"${user}\" to the Secret, and add `username` to the `keys` of ${instance}. (2) Create a second Secret named ${serverSecretText}. ${serverSecret.readBy} reads it there.";
      };
in
builtins.seq complete {
  # `source` and `digest` of the SOPS file, or null when Kix fills neither
  # Secret.
  inherit sops;

  credentials =
    if sops != null then
      scope.mkSecret {
        name = "${scope.instanceName}-credentials";
        keys = [
          "username"
          "password"
        ]
        ++ builtins.attrNames values;
        stringData = values // {
          username = user;
        };
        inherit labels plainKeys;
        inherit (sops) source;
        meta = secretMeta;
      }
    else
      scope.mkSecretRef {
        inherit (complete.out) name;
        keys = [
          "username"
          "password"
        ];
      };

  serverPassword =
    if sops != null then
      serverScope.mkSecret {
        inherit (serverSecret) name;
        inherit type;
        keys = serverKeys;
        stringData = lib.optionalAttrs withUsername { username = user; };
        labels = labels // extraLabels;
        inherit (sops) source;
        meta = secretMeta;
      }
    else
      serverScope.mkSecretRef {
        inherit (serverSecret) name;
        inherit type;
        keys = serverKeys;
      };
}
