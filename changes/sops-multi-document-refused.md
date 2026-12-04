+++
kind = "error"
id = "K3761"
+++
Kix refuses a YAML SOPS file that holds more than one document, in `kix check`, `kix plan`, `kix deploy`, and with a bundle. `sops` decrypts only the first document, so a local deploy used to write that document's keys and drop the rest without a warning, and a bundle refused the file with a wrong reason. Put every key in one flat YAML map in a single document and encrypt the file again.
