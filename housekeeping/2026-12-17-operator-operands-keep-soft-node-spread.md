# 2026-12-17 · `kix/packages/experimental/{datadog-agent,kubevirt,cdi,clickhouse-cluster}` · Some operator-run replicas get placement Kix does not derive, and it may be soft.

The Datadog cluster agent (`override.clusterAgent.replicas`), the KubeVirt
`virt-api` and `virt-controller` replicas, and the CDI apiserver, deployment
and uploadproxy replicas are placed by their operators' defaults. Those
defaults are believed to be preferred hostname anti-affinity, or none, and
were not checked, so a drain can leave two replicas on one node for good.
None of them holds a quorum. clickhouse-cluster asks the Altinity operator for
`podDistribution` `ClickHouseAntiAffinity`, whose CRD text mentions
`preferred`; whether it renders a required rule is unchecked.
