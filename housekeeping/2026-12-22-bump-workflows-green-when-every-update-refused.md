# 2026-12-22 · `.github/workflows/bump-detect.yml` · The bump workflows end green when the Claude API refuses every update they started.

On 2026-12-21 the bump workspace reached its monthly API limit and all 18 updates failed. `Bump detect` and `Bump batch` both ended green that day, so neither showed that no update got through. Only the failed `Bump agent` runs did.
