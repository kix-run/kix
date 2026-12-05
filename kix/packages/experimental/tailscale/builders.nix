# Consumer builders exposed on `root.out` of the tailscale package.
{
  lib,
  kix,
  ns,
  managedLabels,
  config,
  self,
}:
let
  isTracked = v: builtins.isString v && builtins.hasContext v;
  trackedFix = "pass <resource>.out.name, which also orders the custom resource after it, or kix.untrackedRef \"<name>\" for an object Kix does not build.";

  # Return where a builder runs: its name and subject as text, and the
  # `fail` of the calling instance, which names that instance and its
  # package.
  callSite = builder: consumerScope: subject: {
    inherit (consumerScope) fail;
    what = "${builder} ${subject}";
  };

  # Return the Service ports matching `refs` (by port number or name), or all
  # ports when `refs` is null.
  servicePorts =
    site: service: refs:
    let
      declared = service.rawManifest.spec.ports or [ ];
      pick =
        ref:
        let
          matched = builtins.filter (p: (p.port or null) == ref || (p.name or null) == ref) declared;
        in
        if matched == [ ] then
          site.fail {
            message = "${site.what}: Service ${service.name} does not declare port ${toString ref} (declared port numbers: ${
              builtins.toJSON (map (p: p.port or null) declared)
            }). Pass a port number or port name declared in the Service's `spec.ports`.";
          }
        else
          matched;
    in
    if refs == null then declared else lib.unique (builtins.concatMap pick refs);

  # Require a non-empty Service selector so a backend policy never matches all
  # pods in the caller's namespace.
  selectorOf =
    site: service:
    let
      selector = service.rawManifest.spec.selector or null;
    in
    if selector == null || selector == { } then
      site.fail {
        message = "${site.what}: Service ${service.name} has no pod selector (`spec.selector`), so Kix cannot scope an ingress network policy to its backend pods (an empty selector would allow Tailscale proxies to reach every pod in the namespace).";
        fix = "Pass a Service that selects its backend pods.";
      }
    else
      selector;

  # Refuse a Service outside the calling instance's namespace. The policy is
  # built in that namespace, and a NetworkPolicy selects pods only in its
  # own namespace, so it would admit the proxies to none of the Service's
  # pods.
  sameNamespace =
    site: consumerScope: service:
    let
      serviceNs = service.rawManifest.metadata.namespace or null;
      callerNs = consumerScope.namespaceName;
    in
    if serviceNs != null && toString serviceNs != toString callerNs then
      site.fail {
        id = "K5007";
        message = "${site.what}: Service ${service.name} is in namespace ${serviceNs}, but this instance is in namespace ${callerNs}. Kix builds the backend network policy in this instance's namespace, where a network policy cannot select pods in another namespace.";
        fix = "Call this builder from an instance in namespace ${serviceNs}.";
      }
    else
      true;

  # Validate selector and ports regardless of whether an enforcer is present so
  # enabling network policy later cannot uncover a latent error. The policy is
  # ingress-only, so it is null where the cluster does not enforce ingress:
  # it would be the backend's first ingress policy and close it to every
  # other client.
  backendPolicy =
    site: consumerScope:
    {
      service,
      refs,
      policyName,
    }:
    let
      selector = builtins.seq (sameNamespace site consumerScope service) (selectorOf site service);
      ports = servicePorts site service refs;
      enforcer = consumerScope.networkPolicyEnforcer;
      operandOf = service.rawManifest.metadata.annotations.${kix.keys.operandOf} or null;
    in
    builtins.seq selector (
      builtins.deepSeq ports (
        if enforcer == null || !consumerScope.networkPolicyEnforced.ingress then
          null
        else
          enforcer.netpol.mkPolicy {
            mkResource = consumerScope.mkResource;
            inherit selector;
            ingress = [
              (enforcer.netpol.mkCallerIngressRule {
                callerSelector = managedLabels;
                callerNamespace = ns;
                inherit ports;
              })
            ];
            extraArgs = {
              name = "${policyName}-from-tailscale";
              labels = {
                ${kix.keys.policyType} = "ingress-controller";
              };
              # A Service over pods an operator creates names their resource,
              # and the policy selects the same pods. The copy has no string
              # context, so the policy does not wait for that resource.
              annotations = lib.optionalAttrs (operandOf != null) {
                ${kix.keys.operandOf} = builtins.unsafeDiscardStringContext operandOf;
              };
              extraDeps = [ service ];
            };
          }
      )
    );

  mkBackendPolicy =
    consumerScope:
    {
      service,
      port ? null,
      name ? service.name,
    }:
    backendPolicy (callSite "mkBackendPolicy" consumerScope service.name) consumerScope {
      inherit service;
      refs = if port == null then null else [ port ];
      policyName = name;
    };

  backendPort =
    site: service: port:
    let
      declared = service.rawManifest.spec.ports or [ ];
    in
    if port != null then
      (builtins.head (servicePorts site service [ port ])).port
    else if service ? out.port then
      builtins.fromJSON (builtins.unsafeDiscardStringContext service.out.port)
    else if builtins.length declared == 1 then
      (builtins.head declared).port
    else
      site.fail {
        message = "${site.what}: `port` is unset and Service ${service.name} declares ${toString (builtins.length declared)} ports, so Kix cannot choose a default backend port.";
        fix = "Pass port.";
      };

  mkIngress =
    consumerScope:
    {
      name,
      service,
      port ? null,
      hostname ? name,
      annotations ? { },
      labels ? { },
      spec ? { },
    }:
    let
      site = callSite "mkIngress" consumerScope name;
      ruleHosts = builtins.filter (h: h != null) (map (r: r.host or null) (spec.rules or [ ]));
      refusal =
        if lib.hasInfix "." hostname then
          "hostname \"${hostname}\" has a dot. Tailscale uses only the first label as the machine name; pass that label."
        else if spec ? tls then
          "spec sets tls. The package sets tls.hosts from hostname, and the certificate comes from the tailnet; remove it."
        else if spec ? ingressClassName then
          "spec sets ingressClassName, which the package sets to the class tailscale; remove it."
        else if ruleHosts != [ ] then
          "spec.rules sets host ${lib.concatStringsSep ", " ruleHosts}. The operator ignores a rule unless its host equals the TLS host; leave host unset."
        else if spec ? defaultBackend then
          "spec sets defaultBackend, which the package sets from service and port; remove it."
        else
          null;
      defaultPort = backendPort site service port;
      serviceName = builtins.unsafeDiscardStringContext service.name;
      pathPorts = builtins.concatMap (
        path:
        let
          backend = (path.backend or { }).service or null;
          portRef = (backend.port or { }).number or ((backend.port or { }).name or null);
        in
        if
          backend == null
          || builtins.unsafeDiscardStringContext (toString (backend.name or "")) != serviceName
        then
          [ ]
        else if portRef == null then
          site.fail {
            message = "${site.what}: an HTTP path in `spec.rules` points to Service ${serviceName} without specifying a port.";
            fix = "Set backend.service.port.number or .name.";
          }
        else
          [ portRef ]
      ) (builtins.concatMap (rule: (rule.http or { }).paths or [ ]) (spec.rules or [ ]));
    in
    if refusal != null then
      site.fail {
        message = "${site.what}: ${refusal}";
      }
    else
      {
        ingress = consumerScope.mkResource {
          apiVersion = "networking.k8s.io/v1";
          kind = "Ingress";
          inherit name labels annotations;
          spec = lib.recursiveUpdate spec {
            ingressClassName = builtins.appendContext self.ingressClass.out.name (
              builtins.getContext self.deployment.out.name
            );
            tls = [ { hosts = [ hostname ]; } ];
            defaultBackend.service = {
              name = service.out.name;
              port.number = defaultPort;
            };
          };
        };
        policy = backendPolicy site consumerScope {
          inherit service;
          refs = [ defaultPort ] ++ pathPorts;
          policyName = "${name}-ingress";
        };
      };

  refuseUntracked =
    site: field: value: fix:
    if value != null && !(isTracked value) then
      site.fail {
        message = "${site.what}: ${field} is a plain string (\"${value}\") rather than a resource reference, so Kix cannot deploy the referenced object first.";
        inherit fix;
      }
    else
      null;

  crBuilder =
    part: check: consumerScope: args:
    builtins.seq (check consumerScope args) (self.crds.${part}.out.mkCR consumerScope args);

  proxyClassCheck =
    builder: consumerScope: args:
    let
      site = callSite builder consumerScope (args.name or "?");
      proxyClass = (args.spec or { }).proxyClass or null;
    in
    refuseUntracked site "spec.proxyClass" proxyClass trackedFix;

  proxyGroupCheck =
    consumerScope: args:
    let
      spec = args.spec or { };
      site = callSite "mkProxyGroup" consumerScope (args.name or "?");
    in
    builtins.seq (proxyClassCheck "mkProxyGroup" consumerScope args) (
      if
        (spec.type or null) == "kube-apiserver" && ((spec.kubeAPIServer or { }).mode or "auth") != "noauth"
      then
        site.fail {
          message = "${site.what}: this package only supports `kube-apiserver` ProxyGroups in `noauth` mode (`spec.kubeAPIServer.mode` defaults to `auth` when unset), because it does not create the `kube-apiserver-auth-proxy` ServiceAccount or impersonation RBAC.";
          fix = "Set spec.kubeAPIServer.mode = \"noauth\".";
        }
      else
        null
    );

  recorderImage = config.operandImages.tsrecorder;
  mkRecorder =
    consumerScope: args:
    let
      site = callSite "mkRecorder" consumerScope (args.name or "?");
      field = "spec.storage.s3.credentials.secret.name";
      secretName =
        ((((args.spec or { }).storage or { }).s3 or { }).credentials or { }).secret.name or null;
      otherNamespace = secretName != null && consumerScope.namespaceName != ns;
      container = {
        image = kix.image.ref recorderImage;
      }
      // lib.optionalAttrs (recorderImage.pullPolicy != null) {
        imagePullPolicy = recorderImage.pullPolicy;
      };
    in
    builtins.seq
      (refuseUntracked site field secretName
        "the operator reads it from namespace ${ns}. Pass kix.untrackedRef \"<name>\" for a Secret there that Kix does not build, or call mkRecorder from an instance in ${ns} and pass the out.name of a Secret it builds or depends on."
      )
      (
        if otherNamespace then
          site.fail {
            message = "${site.what}: this instance is in namespace ${consumerScope.namespaceName}, while the Tailscale operator reads the Secret named by ${field} from namespace ${ns}. A Recorder with S3 credentials must be built from an instance in ${ns}.";
            fix = "Call mkRecorder from an instance in ${ns} and pass the out.name of a Secret it builds or depends on, or kix.untrackedRef \"<name>\" for a Secret there that Kix does not build.";
          }
        else
          self.crds.recorders.out.mkCR consumerScope (
            args
            // {
              spec = lib.recursiveUpdate { statefulSet.pod.container = container; } (args.spec or { });
            }
          )
      );

  nameserverImage = config.operandImages.k8s-nameserver;
  mkDNSConfig =
    consumerScope:
    {
      spec ? { },
    }:
    self.crds.dnsConfigs.out.mkCR consumerScope {
      name = "ts-dns";
      spec = lib.recursiveUpdate {
        nameserver.image = {
          repo = nameserverImage.repository;
          tag =
            if nameserverImage.digest != null then
              "${nameserverImage.tag}@${nameserverImage.digest}"
            else
              nameserverImage.tag;
        };
      } spec;
    };
in
{
  inherit
    mkBackendPolicy
    mkIngress
    mkRecorder
    mkDNSConfig
    ;
  mkConnector = crBuilder "connectors" (proxyClassCheck "mkConnector");
  mkProxyGroup = crBuilder "proxyGroups" proxyGroupCheck;
}
