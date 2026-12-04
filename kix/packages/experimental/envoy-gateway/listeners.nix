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
        description = "Name of the listener, unique within the Gateway. Routes name it in `parentRefs[].sectionName`.";
      };
      port = mkOption {
        type = types.port;
        description = "Network port the listener accepts connections on.";
      };
      protocol = mkOption {
        description = "Protocol the listener accepts. It decides which route kinds can attach.";
        type = types.enum [
          "HTTP"
          "HTTPS"
          "TLS"
          "TCP"
          "UDP"
        ];
      };
      hostname = optional "Host name the listener matches, such as `example.com` or `*.example.com`. Null matches every host name." types.str;
      tls = optional "TLS settings for an HTTPS or TLS listener." (
        types.submodule {
          options = {
            mode =
              optional
                "`Terminate` ends TLS at the Gateway. `Passthrough` forwards the encrypted stream to the backend (TLS listeners only)."
                (
                  types.enum [
                    "Terminate"
                    "Passthrough"
                  ]
                );
            certificateRefs = optional "References to the Secrets that hold the listener's certificate and key, such as `[ { name = \"example-tls\"; } ]`. An HTTPS listener without them is not rendered." (
              types.listOf (types.attrsOf types.anything)
            );
            frontendValidation = optional "Client certificate validation for the listener, as the Gateway API `frontendValidation` field." (
              types.attrsOf types.anything
            );
            options = optional "Implementation-specific TLS settings, as string keys and values." (
              types.attrsOf types.str
            );
          };
        }
      );
      allowedRoutes = optional "Which routes may attach to the listener." (
        types.submodule {
          options = {
            namespaces = optional "Namespaces whose routes may attach to the listener." (
              types.submodule {
                options = {
                  from =
                    optional
                      "`All` admits routes from every namespace, `Same` from the Gateway's namespace, and `Selector` from namespaces that match `selector`."
                      (
                        types.enum [
                          "All"
                          "Same"
                          "Selector"
                        ]
                      );
                  selector = optional "Label selector for the namespaces whose routes may attach, used when `from` is `Selector`." (
                    types.attrsOf types.anything
                  );
                };
              }
            );
            kinds = optional "Route kinds that may attach, such as `[ { kind = \"HTTPRoute\"; } ]`. Null admits every kind the protocol supports." (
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
