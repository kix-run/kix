#!/usr/bin/env python3
"""Print the files of other packages that a package reads.

Some packages take their release from another package. `loki-logs` imports
`clickhouse-logs/vector-agent.nix` for Vector's version and image, so a
Vector bump changes no file in the `loki-logs` folder. `scripts/check-bump.sh`
counts these files as part of the package.

The script asks Nix to parse each `.nix` file of the package. The parser
turns every path literal into an absolute path and leaves out comments and
strings, so only real references remain. It follows `.nix` files into other
package folders, and so finds files those files read too. It stops at the
edge of `kix/packages`, because the Kix library belongs to no one package.

usage: package_files.py <package-dir>

The paths it prints are relative to the repository root, one to a line.
"""

import re
import subprocess
import sys
from pathlib import Path

# The characters Nix allows in a path literal.
PATH_CHARS = r"[A-Za-z0-9._+/-]+"


def paths_in(nix_file: Path, root: Path) -> set[Path]:
    """Return the paths under `root` that `nix_file` names as path literals."""
    parsed = subprocess.run(
        [
            "nix-instantiate",
            "--extra-experimental-features",
            "pipe-operators",
            "--parse",
            str(nix_file),
        ],
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    found = re.findall(re.escape(str(root)) + "/" + PATH_CHARS, parsed)
    return {Path(p) for p in found}


def files_read(package: Path, root: Path) -> list[str]:
    """Return the files outside `package` and inside `kix/packages` it reads."""
    root = root.resolve()
    package = package.resolve()
    packages = root / "kix" / "packages"
    todo = sorted(package.rglob("*.nix"))
    seen: set[Path] = set()
    found: set[Path] = set()
    while todo:
        nix_file = todo.pop()
        if nix_file in seen:
            continue
        seen.add(nix_file)
        for path in paths_in(nix_file, root):
            if path.is_dir():
                path = path / "default.nix"
            if not path.exists() or not path.is_relative_to(packages):
                continue
            if path.is_relative_to(package):
                continue
            found.add(path)
            if path.suffix == ".nix":
                todo.append(path)
    return sorted(str(p.relative_to(root)) for p in found)


def main() -> int:
    if len(sys.argv) != 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    root = Path(
        subprocess.run(
            ["git", "rev-parse", "--show-toplevel"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
    )
    for path in files_read(Path(sys.argv[1]), root):
        print(path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
