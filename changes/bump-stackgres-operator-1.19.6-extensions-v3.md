+++
kind = "silent"
packages = ["experimental/stackgres-operator"]
+++
With StackGres 1.19.6, `experimental/stackgres-operator` reads the version 3 extensions catalog (`<repository>/v3/index.json`) and no longer reads version 2. The default repository, `extensions.stackgres.io`, already serves version 3. If `sgConfig.extensions.repositoryUrls` names your own mirror, make the mirror serve `v3/index.json` before you upgrade. Otherwise the operator finds no catalog in the mirror and cannot install extensions from it.
