#!/usr/bin/env python3
"""Print a brief with each `${NAME}` replaced by that environment variable.

Usage: fill_brief.py <brief.md>

A value is put in as it is, also when it looks like a placeholder itself.
The script fails when a variable is not set.
"""

import os
import re
import sys
from pathlib import Path


def main():
    brief = Path(sys.argv[1]).read_text()
    try:
        filled = re.sub(r"\$\{([A-Z_0-9]+)\}", lambda m: os.environ[m[1]], brief)
    except KeyError as e:
        print(f"::error::{sys.argv[1]} needs {e.args[0]}, which is not set")
        return 1
    print(filled, end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
