+++
kind = "error"
id = "K7858"
+++
Kix now requires Kubernetes 1.30 or newer. To keep using Kix, upgrade any cluster that runs Kubernetes 1.29 or older to 1.30 or newer, or keep using Kix 0.11 or older with it. Kix commands that connect to a cluster, and the Kix operator, read the Kubernetes version when they connect and stop with error `[K7858]`, which names the version found. The same error stops a command when the API server does not serve aggregated API discovery, such as when it is turned off on the API server or a proxy in front of the API server removes the `Accept` header. Kix uses only aggregated discovery to find the cluster's resource types.
