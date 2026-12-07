+++
kind = "fixed"
+++
After an upgrade, `kix upgrade` searches only the project's scripts and CI files, such as shell scripts, `Makefile`, Nix files, Dockerfiles, `.envrc`, and `.github/workflows/`, for changed commands and flags. It lists a line only when the line runs `kix` with the changed command and every changed flag and value, in any spelling of the flag. A command named without a flag is listed only for a breaking change. Before, it listed every line in any file that mentioned a changed command, such as `kix upgrade` in notes, JSON files, and source code. The release notes now ask you to check scripts and CI only for the commands and flags that the search looks for.
