# 2026-12-25 · `kix/packages/stable/harbor` · A Harbor instance cannot declare its garbage collection schedule.

Harbor deletes no image data until someone schedules garbage collection in
its web page or over its API. The schedule lives in Harbor's database, and
Harbor reads no setting or environment variable for it. A new registry
therefore starts with none, and nothing in `kix plan` or the scorecard says
so. The exporter has no metric for the last run either, so no alert can
notice that it is missing. The "Cleaning up" section of the package's
header is all a user has. Tag retention rules and the audit log purge have
the same gap.
