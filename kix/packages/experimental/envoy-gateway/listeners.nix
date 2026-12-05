# The Gateway API v1 Listener option type and the listeners a Gateway
# renders from it. Used by envoy-gateway and traefik, which both render a
# Gateway from a `listeners` option and publish the result on out.listeners.
{ lib }:
let
  inherit (lib) mkOption types;
  optional =
    description: type:
    mkOption {
      type = types.nullOr type;
      default = null;
      inherit description;
    };
in
{
  # Fields left null are not rendered.
  type = types.submodule {
    options = {
      name = mkOption {
        type = types.str;
        description = "Listener name, unique within the Gateway. Routes can target this listener via `parentRefs[].sectionName`.";
      };
      port = mkOption {
        type = types.port;
        description = "Port the listener receives traffic on.";
      };
      protocol = mkOption {
        description = "Protocol for the listener, which determines the route kinds that can attach.";
        type = types.enum [
          "HTTP"
          "HTTPS"
          "TLS"
          "TCP"
          "UDP"
        ];
      };
      hostname = optional "Hostname the listener matches, such as `example.com` or `*.example.com`. When `null`, the listener matches all hostnames." types.str;
      tls = optional "TLS settings for an HTTPS or TLS listener." (
        types.submodule {
          options = {
            mode =
              optional
                "How the Gateway handles TLS connections. `Terminate` (the Gateway API default when `null`) decrypts TLS at the Gateway; `Passthrough` forwards the encrypted TLS stream to the backend (`TLS` listeners only)."
                (
                  types.enum [
                    "Terminate"
                    "Passthrough"
                  ]
                );
            certificateRefs = optional "References to Secrets holding the listener's TLS certificate and private key, such as `[ { name = \"example-tls\"; } ]`. An HTTPS listener with no `certificateRefs` (unless `envoy-gateway` generates one from `clusterIssuer`) is omitted from the Gateway." (
              types.listOf (types.attrsOf types.anything)
            );
            frontendValidation = optional "Mutual TLS client certificate validation settings (`caCertificateRefs` and optional `mode`) for the Gateway listener." (
              types.attrsOf types.anything
            );
            options = optional "Controller-specific TLS settings for the listener." (types.attrsOf types.str);
          };
        }
      );
      allowedRoutes = optional "Route kinds and namespaces allowed to attach to the listener." (
        types.submodule {
          options = {
            namespaces = optional "Namespaces whose routes may attach to the listener." (
              types.submodule {
                options = {
                  from =
                    optional
                      "Which namespaces may attach routes to the listener. `All` allows every namespace, `Same` (the Gateway API default when `null`) allows only the Gateway's namespace, and `Selector` allows namespaces matching `selector`."
                      (
                        types.enum [
                          "All"
                          "Same"
                          "Selector"
                        ]
                      );
                  selector = optional "Kubernetes label selector (`matchLabels` or `matchExpressions`) choosing namespaces whose routes may attach when `from = \"Selector\"`." (
                    types.attrsOf types.anything
                  );
                };
              }
            );
            kinds = optional "Route kinds allowed to attach, such as `[ { kind = \"HTTPRoute\"; } ]`. When `null`, every route kind supported by `protocol` is allowed." (
              types.listOf (types.attrsOf types.anything)
            );
          };
        }
      );
    };
  };

  # An HTTP listener on 80 and an HTTPS listener on 443, both admitting
  # routes from every namespace. The HTTPS one has no certificate yet, so
  # `active` drops it until the instance sets `tls.certificateRefs`.
  defaults = [
    {
      name = "http";
      port = 80;
      protocol = "HTTP";
      allowedRoutes.namespaces.from = "All";
    }
    {
      name = "https";
      port = 443;
      protocol = "HTTPS";
      tls = {
        mode = "Terminate";
        certificateRefs = [ ];
      };
      allowedRoutes.namespaces.from = "All";
    }
  ];

  # The listeners to render: an HTTPS listener without certificateRefs is a
  # placeholder the cluster operator has not configured yet and is left out.
  # Unset fields are dropped here rather than at rendering, so they stay out
  # of the Gateway's identity hash.
  active =
    listeners:
    map (lib.filterAttrsRecursive (_: v: v != null)) (
      builtins.filter (
        l:
        l.protocol != "HTTPS"
        || (l.tls != null && l.tls.certificateRefs != null && l.tls.certificateRefs != [ ])
      ) listeners
    );
}
