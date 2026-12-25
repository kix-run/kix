+++
kind = "note"
packages = ["harbor"]
+++
Harbor frees no image data until garbage collection runs, and nothing schedules it at first, so a registry nobody cleaned up grows until its storage claim is full. Harbor keeps the schedule in its database, so Kix cannot set it. If you never set one, set it in Harbor's web page under Administration, Clean Up. The `harbor` package's header now has a "Cleaning up" section, which covers the schedule over the API, tag retention, the audit log, and which alert warns before the claim is full.
