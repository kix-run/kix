+++
kind = "note"
library = ["consumers", "kix.interface"]
+++
If a cluster has `consumers`, upgrade it before its consumers, in this order. First, check that each account that deploys a consumer has cluster-wide rights to Namespaces, ResourceQuotas, and LimitRanges, as the entry on ValidatingAdmissionPolicies says. Second, upgrade Kix in the platform's project, build the platform, and follow its warnings about `podSecurity` and `limitRange`. Third, deploy the platform. Last, in each consumer's project, upgrade Kix, replace the interface file with the platform's current one, and deploy. Until a consumer's project is upgraded, its older Kix deploys it without comparing it with what the platform grants now. "Platforms and consumers" on the cluster configuration page of the docs describes how the two work together.
