+++
kind = "changed"
packages = ["node-exporter"]
+++
With node_exporter v1.13.1, `node-exporter` exports the same metrics as before with its default flags, but some flags set through `extraArgs` now give different results. If you set a custom `--collector.netstat.fields`, some `TcpExt_*`, `MPTcpExt_*`, `Ip_OutTransmits`, and `Ip6_OutTransmits` counters are no longer exported (upstream issue prometheus/node_exporter#3916). Check your dashboards and alerts that read `node_netstat_*` series. If you turned on `--collector.cpu.info`, the cpu collector exports `node_cpu_frequency_hertz` only when the cpufreq collector is off or `--collector.cpufreq.enable-cpufreq-prefix` is set. That flag moves the cpufreq collector's metrics to `node_cpufreq_*`. The nvme collector now logs that `node_nvme_namespace_capacity_bytes` is deprecated. Use `node_nvme_namespace_size_bytes` instead.
