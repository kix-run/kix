+++
kind = "silent"
packages = ["experimental/metabase"]
touches-data = true
+++
Metabase 0.66.4 changes three of the database migrations that came with Metabase 0.66. Back up the application database before you upgrade. If Metabase 0.66.1 or 0.66.3 has already run on the database, you can go back by deploying the previous Kix release. If Metabase 0.66.4 is the first 0.66 release to run on the database, because Metabase is newly installed or ran 0.65 or older before, Metabase 0.66.3 refuses to start on that database with the error `Validation Failed: 3 changesets check sum`. Kix does not stop this deploy. To go back to 0.66.3 in that case, scale the Metabase Deployment to zero, run `UPDATE databasechangelog SET md5sum = NULL WHERE id IN ('ge00l6', 'l3sz1n', 'ks9hno');` in the application database, and then deploy the Kix release with Metabase 0.66.3. To go back to Metabase 0.65, scale the Metabase Deployment to zero, run `migrate down` with the 0.66.4 image as Metabase's upgrading guide describes, and then deploy the older release with `kix deploy --accept-migrations`.
