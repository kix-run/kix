# The fields of a ServiceMonitor or PodMonitor that VictoriaMetrics' own
# scrape kinds spell differently (EndpointScrapeParams and
# EndpointRelabelings in the operator's api/operator/v1beta1), and the
# scrape of the kubelets, for which the operator keeps no Service.
{ lib }:
let
  specNames.attachMetadata = "attach_metadata";
  endpointNames = specNames // {
    bodySizeLimit = "max_scrape_size";
    followRedirects = "follow_redirects";
    metricRelabelings = "metricRelabelConfigs";
    proxyUrl = "proxyURL";
    relabelings = "relabelConfigs";
  };
  rename = names: lib.mapAttrs' (name: lib.nameValuePair (names.${name} or name));
  renameEndpoint = rename endpointNames;
in
{
  renameSpec = rename specNames;
  inherit renameEndpoint;

  # Return `out.mkKubeletScrapes` for a provider with this VMNodeScrape
  # builder. A VMNodeScrape reads one path of every node, and gets the `job`
  # and `namespace` that the targets of a kubelet Service would have.
  kubeletScrapes =
    mkVMNodeScrape: consumerScope:
    { name, endpoints }:
    lib.listToAttrs (
      map (
        endpoint:
        let
          suffix = "kubelet-${baseNameOf (endpoint.path or "/metrics")}";
        in
        lib.nameValuePair suffix (
          mkVMNodeScrape consumerScope {
            name = "${name}-${suffix}";
            spec = renameEndpoint (
              endpoint
              // {
                port = "10250";
                relabelings = lib.optionals (endpoint.relabelings or null != null) endpoint.relabelings ++ [
                  {
                    targetLabel = "job";
                    replacement = "kubelet";
                  }
                  {
                    targetLabel = "namespace";
                    replacement = "kube-system";
                  }
                ];
              }
            );
          }
        )
      ) endpoints
    );
}
