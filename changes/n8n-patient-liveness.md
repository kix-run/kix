+++
kind = "fixed"
packages = ["experimental/n8n"]
+++

`n8n` restarts a busy main instance, worker, or task runner later: after about 2 minutes without an answer instead of 30 seconds, as upstream's chart does. A restart ends the workflows that are running. The pods restart once with this update.
