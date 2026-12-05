+++
kind = "fixed"
+++
An add-on API that is down, such as `metrics.k8s.io` when its APIService cannot reach its Service, no longer stops every `kix plan` and `kix deploy`. Kix names the API and goes on, and stops only when the build, an object it would delete or keep, or the rebuilding of a previous deploy needs that API's types. `kix status` checks everything else, prints a warning that names the API, and lists it in the new `unavailable` field of its JSON output. `kix gc`, `kix snapshot`, `kix diff`, `kix plan --read-only`, and `kix rollback` still stop, because they must see every object, and now name the API at once instead of failing after about 20 seconds of retries.
