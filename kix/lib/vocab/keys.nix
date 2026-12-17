# Expose the `kix.run/*` annotation and label keys and their canonical
# values from `core/annotations.nix` (`kix.keys`, `kix.keyValues`).
_:

let
  kixAnnotations = import ../core/annotations.nix;
in
{
  # Expose annotation keys from `core/annotations.nix`.
  keys = kixAnnotations.keys;

  # Expose canonical annotation values from `core/annotations.nix`.
  keyValues = kixAnnotations.values;
}
