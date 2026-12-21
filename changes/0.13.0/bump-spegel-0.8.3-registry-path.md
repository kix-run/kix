+++
kind = "silent"
packages = ["experimental/spegel"]
+++
`spegel` 0.8.3 exits at startup when containerd reports a registry config path that does not contain `cluster.containerd.registryConfigPath`. Earlier versions started anyway and wrote mirror files at a path that containerd does not read, so the mirror did nothing. Before you upgrade, check that each node's containerd `config_path` contains the path in `cluster.containerd.registryConfigPath`, and set the option to the path containerd reports if they differ. If a pod logs `does not contain configured path`, this is the cause. To go back, deploy the previous Kix version.
