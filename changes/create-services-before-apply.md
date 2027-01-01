+++
kind = "fixed"
+++
Kix now creates a new Service that gets a cluster IP with a plain create before it applies it. Inside a vCluster virtual cluster, a Service that Kix deployed was deleted and recreated a moment later without Kix's field ownership and annotations. Kix then reported it as missing until the next deploy, and a deploy that changed a port of it failed with `Duplicate value`. A Service that an earlier Kix deployed into a virtual cluster keeps that second problem until you delete it and deploy again, and the error now says so. Headless and `ExternalName` Services are applied as before.
