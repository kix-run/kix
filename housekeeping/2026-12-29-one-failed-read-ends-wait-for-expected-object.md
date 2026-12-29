# 2026-12-29 · `cli/kix/src/cluster/readiness/imports.rs` · One failed request ends the wait for an object that another controller creates.

`wait_for_expectations` asks every two seconds whether the object in `kix.run/expects` exists. "Not found" makes it ask again. Any other error, such as a timeout or a 503 from the apiserver, fails the object at once with "lookup failed". A deploy that runs while the apiserver restarts can stop there. The wait could go on until its own timeout and name the last error then.
