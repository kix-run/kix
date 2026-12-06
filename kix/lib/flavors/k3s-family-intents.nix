# Network policy intents that the k3s and rke2 flavours share. RKE2 is built
# from k3s and ships CoreDNS, metrics-server, Traefik, and the helm-controller
# with the same ports, so both flavours call these functions and pass their own
# intent names and pod selectors.

{ lib }:
rec {
  apiserver = {
    to = "apiserver";
  };
  tcp = port: {
    inherit port;
    protocol = "TCP";
  };
  inKubeSystem =
    podSelector: intent:
    {
      namespace = "kube-system";
      inherit podSelector;
    }
    // intent;

  # Return the CoreDNS intents. The flavour declares them itself rather than
  # on `platform-dns`, because `platform-dns` is optional and may stay
  # inactive while `kube-system` default-deny is active.
  coredns =
    prefix:
    let
      selector = {
        "k8s-app" = "kube-dns";
      };
      udp53 = {
        port = 53;
        protocol = "UDP";
      };
    in
    {
      "${prefix}-coredns-egress" = inKubeSystem selector {
        egress = [
          apiserver
          {
            to = "world";
            ports = [
              udp53
              (tcp 53)
              (tcp 443)
            ];
          }
        ];
      };
      # Pods and node resolvers query CoreDNS. The `cluster` entity names the
      # nodes as well as the pods.
      "${prefix}-coredns-ingress" = inKubeSystem selector {
        ingress = [
          {
            from = "world";
            entities = [ "cluster" ];
            ports = [
              udp53
              (tcp 53)
            ];
          }
        ];
      };
    };

  # Return the metrics-server intents.
  metricsServer =
    { prefix, selector }:
    {
      # The `apiserver` egress target also permits `host` and `remote-node`
      # identities on all ports, which covers scraping each kubelet on 10250.
      "${prefix}-metrics-server-egress" = inKubeSystem selector {
        egress = [ apiserver ];
      };
      # The `cluster` entity includes the host-networked API server calling
      # metrics-server.
      "${prefix}-metrics-server-ingress" = inKubeSystem selector {
        ingress = [
          {
            from = "world";
            entities = [ "cluster" ];
            ports = [ (tcp 10250) ];
          }
        ];
      };
    };

  # Return the Traefik intents for the chart's default entry points.
  traefik =
    { prefix, selector }:
    let
      ports = [
        (tcp 8000)
        (tcp 8443)
      ];
    in
    {
      "${prefix}-traefik-egress" = inKubeSystem selector {
        egress = [
          apiserver
          # Proxies to backends on any port in any namespace.
          { to = "all-pods"; }
        ];
      };
      "${prefix}-traefik-ingress" = inKubeSystem selector {
        ingress = [
          {
            from = "world";
            inherit ports;
          }
          # In-cluster clients and NodePort traffic SNATed from a node. The
          # `cluster` entity names the nodes as well as the pods.
          {
            from = "world";
            entities = [ "cluster" ];
            inherit ports;
          }
        ];
      };
    };

  # Return an API server egress intent for the `helm-install` Job of each
  # chart in `charts`, named `<namePrefix><chart>-egress`. The helm-controller
  # runs these Jobs on the pod network.
  helmInstall =
    { namePrefix, charts }:
    lib.listToAttrs (
      map (chart: {
        name = "${namePrefix}${chart}-egress";
        value = inKubeSystem { "helmcharts.helm.cattle.io/chart" = chart; } {
          egress = [ apiserver ];
        };
      }) charts
    );
}
