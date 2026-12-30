+++
kind = "silent"
cli = ["kix compliance audit"]
+++

`kix compliance audit` now reports some controls differently for the same cluster. Before, it marked every control as `satisfied`, also those that Kix does not check, such as SOC 2 CC7.2 (monitoring) and DORA Article 12 (backups), and those whose scorecard rules reported warnings. A control now reads `not-satisfied` when one of its rules reported a warning that nobody has fixed or accepted. It reads `not checked by Kix` when Kix has no rule for it, or when the cluster turned one of its rules or the scorecard off. When findings were accepted or lowered to `info`, `audit-report.md` reads `satisfied, with exceptions` and lists them with their reasons. If you gave an earlier audit bundle to an auditor, create it again and send the new one. `kix-scorecard.json` now lists the rules that ran in `rules`.
