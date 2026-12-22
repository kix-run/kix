# 2026-12-22 · `.github/bump/detect.py` · Reaching the Claude API's monthly limit marks every running package update as failed for good.

On 2026-12-21 the bump workspace reached its monthly limit, and all 18 updates that `bump-detect.yml` had started failed. `detect.py` starts no second run for a version whose run failed, so none of the 18 starts again when the limit resets on 2027-01-01, unless upstream publishes a newer version.

The job log says only "the agent gave no valid outcome". The API's message, "You have reached your specified workspace API usage limits", is in `transcript.jsonl` in the run's `bump-agent` artifact. The `escalate` job also started three of the updates again with Opus, and those runs failed at their first request.

`Bump detect` and `Bump batch` both ended green that day, so neither showed that no update got through.
