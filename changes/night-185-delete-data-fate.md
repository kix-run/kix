+++
kind = "fixed"
cli = ["kix plan"]
+++
An orphan that the dry run did not try to delete, because the dry run stopped before its prune, now has the prune fate `delete_not_checked`. Before, it had the fate `delete`, which means the dry-run delete was accepted. An orphan Kix has no manifest of is now marked `(may hold data: not read)` instead of being listed as holding no data.
