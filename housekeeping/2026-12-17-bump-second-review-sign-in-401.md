# 2026-12-17 · `.github/workflows/bump-agent.yml` · The second review of a risky bump sometimes fails to sign in to the Claude API.

The review then stops and the bump goes to a person as `needs-decision`, although nothing is wrong with the update. It happened to grafana 13.4.0 (run 50031673174): the review's first request got "Token exchange failed with status 401", it retried once, and it stopped. victoria-metrics 1.158.0 (run 47883293290) failed the same step and may have the same cause. Three other reviews on 2026-12-17 signed in without trouble.

One suspect: the refresher in the step "Run the agent" rewrites `$RUNNER_TEMP/gha-jwt` every 120 seconds with `curl | jq > file.new && mv`. The step runs under `bash -e` without pipefail, so a failed curl would replace a good token with an empty file. The log shows no curl error, so this is not confirmed.
