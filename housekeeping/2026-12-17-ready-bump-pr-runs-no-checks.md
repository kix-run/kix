# 2026-12-17 · `.github/workflows/` · Marking a draft bump pull request ready does not start its checks.

A bump that needs a person opens as a draft. Once a maintainer marks it ready, `bump-batch.yml` still skips it with "checks have not passed", because the check workflows run on `pull_request` without the `ready_for_review` type. On 2026-12-17 #559, #643, #645 and #657 had to be closed and reopened to start their checks.
