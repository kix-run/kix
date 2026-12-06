+++
kind = "fixed"
packages = ["experimental/metabase"]
+++
`metabase` runs Metabase 0.65.8, which fixes bugs from 0.65.7 and earlier. Saving a question whose latest revision predates Metabase recording its version in revisions creates a revision again, and that question's revision history loads instead of failing with an error. Serialization imports work again after you un-hide a table. PostgreSQL queries built on multi-stage saved questions or cached models are fast again. The new version adds nothing to the application database, so going back to 0.65.7 is a plain deploy of the previous package.
