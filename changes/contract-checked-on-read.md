+++
kind = "added"
+++
A package can declare `deps.<arg>.contract`, such as `deps.database.contract = kix.contracts.postgresDatabase`. Kix checks the contract when the package reads `<arg>.out`. When an import leaves out a field, such as `out.host`, the error now names the import and the field, for every package of Kix that reads a contract. Before, Nix stopped with `attribute 'host' missing`.
