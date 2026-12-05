# 2026-12-03 · `discussions/172b_bump_workflow_operations.md` · The bump design doc still says the pull request names the agent's cost.

Step 7 of the doc (line 247) says the pull request "names the issue, the model, the cost". The description no longer gives the cost. `.github/workflows/bump-agent.yml` writes it to the workflow run summary instead. The doc also does not describe the hold for a bump that moves an image.
