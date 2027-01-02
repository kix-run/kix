# 2027-01-02 · `kix deploy --timeout` · A package cannot say that one of its objects needs longer to become ready.

`--timeout` holds for every object of a deploy. A certificate that is issued through DNS or a long database migration can need more time than the rest. The person who deploys has to know this and raise the limit for everything, and then a broken program is reported later as well. Look at `total_limit` and `DEFAULT_TIMEOUT` in `cli/kix/src/cluster/readiness/mod.rs`.
