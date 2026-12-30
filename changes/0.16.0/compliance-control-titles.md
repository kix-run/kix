+++
kind = "silent"
cli = ["kix compliance audit"]
+++

`kix compliance audit` now gives each control the subject that its framework gives it, and checks it with the scorecard rules that are evidence for it. If you gave an earlier audit bundle to an auditor, create it again and send the new one. The report called SOC 2 CC6.1 "Change Management", and that criterion covers logical access. It described DORA Article 9(4)(c) as detection, and that point covers access to information. SOC 2 CC6.2 and ISO 27001 A.8.25 are gone, because Kix has no evidence for them, and DORA Article 9(4)(e) on change management is new. The control `art.28` is now `art.28.3`, also in `assessment-results.json`.

The same build can now give other results. SOC 2 CC6.8, ISO 27001 A.8.9 and A.8.22, and DORA Article 9(4)(c) now have rules, so they can be `not-satisfied`. The controls on change management and NIS2 Article 21(2)(a) are now `not checked by Kix`, and so is a control when one of its rules did not run. The report lists every accepted finding, also one of a rule that belongs to no control.
