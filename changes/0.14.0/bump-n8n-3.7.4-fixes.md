+++
kind = "fixed"
packages = ["experimental/n8n"]
+++
n8n 3.7.4, which `n8n` (`packages.experimental.n8n`) now deploys, fixes three bugs of 3.6.6. When every connection to PostgreSQL is stuck, n8n rebuilds its connection pool, where 3.6.6 stayed down until a restart. A sub-workflow that stores a file and then waits can read the file after it resumes. A sub-workflow that its parent does not wait for can read files from the parent's trigger after the parent ends.
