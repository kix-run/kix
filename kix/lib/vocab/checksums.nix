# Restart pods, or run a Job again, when what they read changes
# (`kix.checksums`).
{ lib }:

{
  # Return the pod template annotations `checksum/<key>`, one for each resource
  # or dependency in `entries` that has a content hash. Null is skipped, and so
  # is a Secret that Kix does not build (`secret-ref`): Kix does not know its
  # data, so only a tool such as reloader can restart the pods.
  checksums =
    entries:
    lib.mapAttrs' (key: entry: lib.nameValuePair "checksum/${key}" entry.out.contentHash) (
      lib.filterAttrs (_: entry: entry != null && entry.out.contentHash or null != null) entries
    );
}
