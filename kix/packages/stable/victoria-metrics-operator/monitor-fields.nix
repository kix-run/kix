# The fields of a ServiceMonitor or PodMonitor that VictoriaMetrics' own
# scrape kinds spell differently (EndpointScrapeParams and
# EndpointRelabelings in the operator's api/operator/v1beta1).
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
in
{
  renameSpec = rename specNames;
  renameEndpoint = rename endpointNames;
}
