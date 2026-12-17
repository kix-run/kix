+++
kind = "fixed"
packages = ["experimental/arc-runner-set"]
+++
The runner image now installs `libatomic1`, which Node.js 25 and later need. Before, a job that set up Node.js 25 with `actions/setup-node` failed with `libatomic.so.1: cannot open shared object file`. Those jobs now start.
