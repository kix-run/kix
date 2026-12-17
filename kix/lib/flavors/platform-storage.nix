# Return the `platform-storage` instance for a platform's default
# StorageClass.
#
# A flavour names the class once, and the import sets both `out.name` and
# `out.storageClassName` to it, so a workload that asks for the class gets the
# platform's default storage.

{ kix }:
name: {
  package = kix.mkImport {
    kind = "StorageClass";
    apiVersion = "storage.k8s.io/v1";
    roles = [ "storageClasses" ];
    out = {
      storageClassName = name;
      inherit name;
    };
  };
}
