# 2026-12-29 · `kix/lib/scope/builders.nix` · `needs.hostNetwork = " "` passes, although a reason made of blanks says nothing.

Two local `isReason` functions in `builders.nix` compare with the empty string and do not trim. `core/availability.nix` has one that trims, and `scorecard.nix` has two regular expressions. One function in `core/` would replace all of them. A definition with a blank reason builds today and would then fail, so the change needs an `error` record.
