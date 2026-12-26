# Secret Primitives

**Always use `scope.mkSecret` or `scope.mkSecretRef` for secrets**: never raw `scope.mkResource { kind = "Secret"; }`. The secret primitives provide an enriched `out` API with build-time key validation and dependency tracking.

## `scope.mkSecret`: Kix-managed secret

Creates a Kubernetes `Secret` resource with an enriched `out`, populated from inline `stringData` or a SOPS `source`. When `source` is set, Kix records the encrypted file's SHA-256 digest in `kix.run/sops-digest` and exposes it as `out.sops.digest`. Every declared key must have a value in `stringData` or come from the SOPS `source`; otherwise the build fails.

```nix
creds = scope.mkSecret {
  name = "${scope.instanceName}-credentials";
  stringData = {
    username = "admin";
    password = config.password;
  };
  # keys auto-derived from stringData. Explicit keys for SOPS mode:
  # keys = [ "username" "password" ];
  # source = ./secrets/creds.yaml;
  # type = "Opaque";  # default
};
```

`mkSecret` stamps where each key's value comes from (`kix.run/secret-sources`, `username=plain,password=sops`): `inline` (in the expression), `sops`, `controller` (a controller writes it), or `plain`. `plainKeys = [ "username" ]` marks an inline value that is not a credential; a basic-auth username is plain by type. The `security.secretSourceAccepted` rule compares the stamp with `cluster.secrets.accept` (`docs/src/content/docs/reference/cluster-configuration.mdx` `#clustercontainerd-clustermaintenance-and-clustersecretsaccept` and `docs/src/content/docs/reference/scorecard-and-rules.mdx` `#built-in-security-rules`), so a Secret that mixes a host and a password needs `plainKeys` for the host, or the host moves to `out`.

## `scope.mkSecretRef`: externally-managed secret

References a secret that exists outside Kix (Vault, ESO, cert-manager, operator-provisioned). Emits a `PackageInstance` import marker with `kix.run/mode=import` that the deploy CLI polls before running the wave that depends on it: if the Secret is missing or the declared keys aren't populated, the wave fails fast.

```nix
appSecret = scope.mkSecretRef {
  name = "my-app-secret";
  keys = [ "API_KEY" "DB_URL" ];  # for build-time validation AND presence check at deploy time
};
```

List every key a pod reads by name. `keys = [ ]` is allowed only when no pod does: pods use the Secret whole (`envFrom`, a volume without `items`), and the deploy checks only that it exists. A named read of a key of such a ref fails cross-resource check 22.

**Gotcha 1: the marker must be in the returned attrset, not just `let`.** Package build functions only emit resources that `collectTypedAttrs` finds in the returned attrset. A `mkSecretRef` stashed in a `let` binding will *not* produce a manifest. Always `inherit` the ref in the return attrset:

```nix
let
  superuserSecret = scope.mkSecretRef { ... };
in {
  inherit superuserSecret;   # <- required, otherwise no marker manifest
  root = {
    resource = self.cluster;
    out.superuserSecret = superuserSecret;
  };
}
```

**Gotcha 2: wave ordering for operator-provisioned secrets.** If the Secret is created by an operator *after* some CR is applied (e.g. StackGres auto-creates `Secret/<cluster-name>` when it reconciles an `SGCluster`), the marker needs an explicit `requires` edge to that CR. Otherwise the marker lands in wave 0, the readiness poll starts before the operator has had a chance to materialize the Secret, and the deploy times out.

```nix
# stackgres-cluster: the operator creates Secret/<cluster> when it
# reconciles the SGCluster.
superuserSecret = scope.mkSecretRef {
  inherit name;
  keys = [ "superuser-username" "superuser-password" ];
  requires = [ self.cluster ];   # <- wait for the CR that makes the Secret
};
```

`requires` is also the right place to re-add a dep edge when you had to `unsafeDiscardStringContext` a name (because `mkSecretRef`'s `name` flows through `builtins.toFile`, which forbids store-path context).

**Gotcha 3: Kix cannot see an address inside the Secret.** If a pod reads a URL or host from a Secret that Kix does not build, Kix derives no network policy for that connection, and no warning says so. Under default deny the connection is blocked. State the connection where the pod reads the key:

```nix
# CloudNativePG writes the database URL to Secret/<cluster>-app.
# `postgres` is the cnpg-cluster dependency.
env = databaseUrl.out.mkEnv {
  DATABASE_URL = kix.facts.connect (builtins.getContext postgres.out.fqdn) "uri";
};
```

If the pod can take the host from `postgres.out.fqdn` and only the password from the Secret, do that instead: Kix then sees the address.

## Secret `out` API (same for both)

```nix
secret.out.name              # K8s name with dependency context
secret.out.keys              # declared key list
secret.out.type              # "Opaque" etc.

# Single key reference -> { valueFrom.secretKeyRef = { name, key }; }
secret.out.keyRef "password"

# Map env var names to secret keys -> [{ name, valueFrom.secretKeyRef }]
secret.out.mkEnv { DB_PASS = "password"; DB_USER = "username"; }

# Inject all keys -> { secretRef = { name }; }
secret.out.envFrom

# Volume -> { name, secret.secretName }
secret.out.volume "creds-vol"
```

`keyRef` and `mkEnv` validate keys at build time:
```nix
secret.out.keyRef "typo"
# -> error: secret "db-creds" does not declare key "typo"
#   declared keys: username, password
```

## Usage patterns

```nix
# Environment variables (most common)
env = creds.out.mkEnv {
  DB_PASSWORD = "password";
  DB_USER = "username";
};

# Single key with custom env name
env = [ (creds.out.keyRef "password" // { name = "DB_PASSWORD"; }) ];

# All keys as env vars
envFrom = [ creds.out.envFrom ];

# Volume mount (use with kix.mount.secret for full mount injection)
volumes = [ (creds.out.volume "creds-vol") ];
```

`kix.mkEnvVars` accepts a `keyRef` as a value, so a mixed map needs no `mkEnv` split:

```nix
env = kix.mkEnvVars {
  DB_HOST = db.out.host;
  DB_PASSWORD = creds.out.keyRef "password";
};
```

An operator that syncs a Secret from an external store has a builder that does this for you: `external-secrets` (`out.mkExternalSecret`) and `infisical-operator` (`out.mkInfisicalStaticSecret`) return `out.secretRef { keys; }`, a `mkSecretRef` ordered after the custom resource (`docs/src/content/docs/reference/secrets-crds-and-rbac.mdx` `#scopemksecretref`). Prefer them to a hand-made `mkSecretRef` with `requires`.

That is also how a `kix.healthCheck` probe gets a credential: its `env` callback returns an attrset that goes through `mkEnvVars`, so `CLICKHOUSE_PASSWORD = self.credentials.out.keyRef "password";` gives the probe Job the value, the dependency edge, and the key check. Never render a password into the probe's ConfigMap or its `out`.

## The site chooses the source

A package never takes a credential as a string option or a SOPS path option. It takes a secret dependency, and the cluster file picks the instance behind the alias: `packages.secret` with `stringData` (value in the build), `packages.secret` with `source` (SOPS, decrypted at deploy), or `packages.secret-ref` (a Secret an operator, cert-manager, or a person creates). All three share the alias and the `out` API. A cluster that forbids a source sets `cluster.secrets.accept`; the `security.secretSourceAccepted` rule then reports the instance, Secret, and keys, and fails the build when `scorecard.maxDefaultLevel = "error"` or `scorecard.levels."security.secretSourceAccepted" = "error"` (the default cap is warning).

Configuration a program reads from a Secret (Alertmanager) is rendered from options, so its key is `inline`. Such a package offers a non-Secret route where the custom resource has one (`configRawYaml`), an optional secret dependency in place of the rendered Secret, and classifies the rendered Secret `configuration` (`meta.classification`) while refusing inline credential keys, so a cluster can list `configuration` in `cluster.secrets.accept`.

## Standalone packages for DI

`kix/packages/stable/secret` and `kix/packages/stable/secret-ref` wrap the primitives as first-class instances:

```nix
# Cluster definition: a standalone secret for DI. `aliases` names the
# contract the consumer's dependency asks for (`providerCredentials`,
# `valkeyPassword`), never a bare `credentials`.
instances.my-ns.cloudflare-api = {
  package = packages.secret;
  aliases = [ "providerCredentials" ];
  config = {
    keys = [ "api-token" ];
    source = ./secrets/cloudflare-api.yaml;
  };
};

# External secret ref for DI
instances.my-ns.vault-creds = {
  package = packages.secret-ref;
  config.keys = [ "username" "password" ];
};

# A consumer resolves `providerCredentials` by alias, or is wired explicitly:
instances.my-ns.my-app.deps.providerCredentials = ref.my-ns.cloudflare-api;
```

A package reads a secret dep through one binding made by `kix.contracts.secret.helpers.use`, so a dependency that is not a secret, or lacks a key, fails with the secret's name before any `keyRef` throws:

```nix
creds = kix.contracts.secret.helpers.use { inherit scope; arg = "providerCredentials"; dep = providerCredentials; keys = [ "api-token" ]; };
env = kix.mkEnvVars { API_TOKEN = creds.out.keyRef "api-token"; };
```

Do not check keys in `deps.<x>.assertions`: they run after `keyRef` has already thrown.

## DON'T: reference secrets by raw string

```nix
# BAD -- no dependency tracking, no key validation
envFrom = [{ secretRef.name = "my-secret"; }];

# GOOD -- tracked, validated
envFrom = [ self.secret.out.envFrom ];
```
