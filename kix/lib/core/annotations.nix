# Kix's Kubernetes domain and all annotation, label, and API names built on it.
#
# Keep `domain` in sync with `cli/kix-core/src/manifest/keys.rs` (enforced by the
# `no_other_file_spells_a_kix_domain` Rust test). Packages access these keys
# through `kix.keys`.
rec {
  # DNS domain prefix for Kix annotations and labels, and the API group for
  # Kix CRDs.
  domain = "kix.run";

  group = domain;

  apiVersion = "${group}/v1alpha1";

  # Return the address of a page of the Kix documentation, such as
  # `docsUrl "reference/package-anatomy/#options"`.
  docsUrl = page: "https://${domain}/docs/${page}";

  # Return a domain-prefixed annotation or label key.
  key = name: "${domain}/${name}";

  # Retired Kix domains kept reserved by the scorecard so legacy annotations
  # are not flagged as unowned. Keep in sync with `DOMAINS` in
  # `cli/kix/src/legacy_domain/`.
  legacyDomains = [ "kix.dev" ];

  keys = {
    # Stamped by the CLI at load time, not here. Listed so the checkers and
    # the tests that read them have a name to use.
    identityHash = key "identity-hash";
    package = key "package";
    packageNamespace = key "package-namespace";
    lifecycle = key "lifecycle";
    builtVia = key "built-via";

    # Written to live objects after apply, by the CLI.
    activations = key "activations";
    appliedHash = key "applied-hash";

    # Records: Activation and PackageInstance.
    root = key "root";
    inverseDeps = key "inverse-deps";
    packageRequires = key "package-requires";
    postHooks = key "post-hooks";
    previous = key "previous";
    deployedAt = key "deployed-at";
    # A label, not an annotation, so records list per cluster.
    clusterLabel = key "cluster";
    # Label on the Activation record of a build whose definition sets
    # `cluster.kubernetes.uid`: the UID of the target cluster's kube-system
    # Namespace. A label so deploys can list the records that carry one.
    kubernetesUidLabel = key "kubernetes-uid";
    # Label on each namespace rendered by a consumer cluster so platform
    # ingress rules can select the consumer's namespaces.
    consumerLabel = key "consumer";
    mode = key "mode";

    # Import markers.
    importKind = key "import-kind";
    importApiVersion = key "import-apiversion";
    importName = key "import-name";
    # Stamped only when the imported object is in another namespace than
    # the marker.
    importNamespace = key "import-namespace";
    # Stamped with `existence` when `mkImport` sets `waitFor`.
    importWaitFor = key "import-wait-for";
    importFqdn = key "import-fqdn";
    importSecretKeys = key "import-secret-keys";
    # Stamped on CRD ref markers (`scope.mkCRDRef` and `mkImport` `crds`) to
    # record the kind, default version, comma-separated served versions, and
    # scope (`Namespaced` or `Cluster`) for check 21 and the deploy engine.
    crdKind = key "crd-kind";
    crdVersion = key "crd-version";
    crdServedVersions = key "crd-served-versions";
    crdScope = key "crd-scope";
    serviceSelector = key "service-selector";
    servicePorts = key "service-ports";
    serviceLabels = key "service-labels";

    # "true" or "false": whether the object holds data that removing it can
    # lose. `mkResource` writes it from the kind's `holdsData` declaration on
    # `scope.mkCRD` or `scope.mkCRDRef`, or from the shape of a built-in kind
    # (`holdsDataOf`). Migration pair detection reads it.
    holdsData = key "holds-data";

    # The version the data of the object belongs to, such as "9.2", from the
    # `dataVersion` argument of the builder. A deploy stops before it applies
    # an older version than the live object has.
    dataVersion = key "data-version";

    # JSON: the value of each field of the object that Kubernetes does not
    # let change on a live object, as a hash, with what a replace does to
    # the objects it owns (`kindFacts.fixedFieldsOf`). Kix does not send it
    # to the cluster. A deploy stores it in the object's revision and
    # replaces the object when a later build records another value.
    fixedFields = key "fixed-fields";

    # "keep" on an object its package wants left on the cluster when it
    # leaves the build (`whenRemoved = "keep"` on the builder). Kix does not
    # send it to the cluster. A deploy stores it in the object's revision,
    # and no prune or `kix gc` deletes the object once it is an orphan.
    whenRemoved = key "when-removed";

    # Graph and deploy behaviour.
    dependsOn = key "depends-on";
    readiness = key "readiness";
    rerun = key "rerun";
    # The resource's `out.contentHash`. `mkResource` writes it on every
    # resource that carries `rerun`, and the deploy engine compares it to
    # decide whether a Job runs again.
    rerunHash = key "rerun-hash";
    # Field paths a resource cedes to another manager after creation.
    cedeFields = key "cede-fields";
    # Comma-separated `apiVersion|Kind|name` entries for external objects that
    # deploy waits for before applying this resource.
    expects = key "expects";

    # Secrets.
    sopsSource = key "sops-source";
    # The SHA-256 of the encrypted SOPS file, in hex. The deploy checks the
    # file against it before decrypting.
    sopsDigest = key "sops-digest";
    secretKeys = key "secret-keys";
    # Comma-separated `key=source` pairs (`*=controller` when a controller
    # populates the whole Secret) read by the `security.secretSourceAccepted` rule.
    secretSources = key "secret-sources";
    secretType = key "secret-type";
    classification = key "classification";
    rotationPolicy = key "rotation-policy";

    # Derived policy and package claims.
    policyType = key "policy-type";
    # The hook that built the object, such as `netpol`. Only the emitter a
    # hook receives (`ctx.emit`) writes it. The package builders refuse it,
    # so a package cannot pass its own object off as one Kix derived.
    # Check 12 skips a network policy that carries it.
    derivedBy = key "derived-by";
    operandOf = key "operand-of";
    # Comma-separated ids from `plugins/netpol/widening.nix` on a generated
    # NetworkPolicy that allows more traffic than the Cilium policy for the
    # same rules. The `noWidenedNetworkPolicy` scorecard rule reads it.
    networkPolicyWidened = key "network-policy-widened";
    monitorsExternalService = key "monitors-external-service";
    # The port on a ServiceMonitor or VMServiceScrape whose targets run on the
    # nodes' network and are no pods Kix builds.
    scrapesNodePort = key "scrapes-node-port";
    role = key "role";
    dbCluster = key "db-cluster";
    autoInstantiated = key "auto-instantiated";
    # JSON on a ServiceAccount bound with `kix.cloudIdentity.use`: the
    # cloud identity the instance gives the package and the mechanism that delivers
    # it. Some mechanisms put nothing else on the object, so this is where a
    # diff and other tools read the identity.
    cloudIdentity = key "cloud-identity";
    # JSON on a workload whose pods use a ServiceAccount bound with
    # `kix.cloudIdentity.use`: the environment variables the mechanism's
    # platform adds to each container (`env`, a name mapped to its value or
    # null), the mechanism's `description`, a `fix`, the pod annotation that
    # exempts containers (`skip`), and the other mechanisms of the cloud
    # with their variable names (`alternatives`). The deploy checks the
    # workload's new pods against it.
    cloudIdentityEnv = key "cloud-identity-env";
    optionalActivated = key "optional-activated";
  };

  # Kix annotations that stand for data Kix writes into the object at deploy
  # time. `out.contentHash` leaves out every other `kix.run/*` key, so these
  # are the only ones that change it.
  contentKeys = [ keys.sopsDigest ];

  # Values Kix gives its own keys, where more than one module compares them.
  values = {
    # Instructs the deploy engine to delete and recreate a Job instead of
    # patching it when the manifest changes or the previous run failed.
    # Stamped by `kix.healthCheck` and validated by check 16.
    rerunOnChange = "on-change";

    # A PackageInstance in this mode is a marker for a resource Kix
    # references but does not own.
    importMode = "import";
  };
}
