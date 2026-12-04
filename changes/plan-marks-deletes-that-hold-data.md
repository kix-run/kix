+++
kind = "changed"
+++
Kix now labels objects it is about to delete that may hold data, such as PersistentVolumeClaims and database custom resources, with `(holds data)`. The label appears in the text output of `kix plan`, `kix plan --read-only`, `kix diff`, and the confirmation of `kix deploy --prune` and `kix rollback`, which also count these objects in the line above the list, in the list of prune deletes that will wait, and in the list `kix gc` asks you to confirm. JSON plan output sets `holds_data: true` on matching `prune` entries. The deploy progress lines, the deploy log's JSON events, and Markdown output (`-o markdown`) do not carry the label. Kix still deletes these objects like any other removed resource.
