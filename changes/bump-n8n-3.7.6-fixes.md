+++
kind = "fixed"
packages = ["experimental/n8n"]
+++
n8n 3.7.6, which `n8n` (`packages.experimental.n8n`) now deploys, shows the data of an execution that calls a stored sub-workflow using a credential of a team project, where 3.7.4 hid it from users without access to that credential. It also reads files from Azure Blob Storage with a single request.
