+++
kind = "note"
packages = ["experimental/arc-runner-set"]
+++
The first deploy of `arc-runner-set` 2.339.1 changes each runner set's pod template, so the controller replaces the listener and the idle runners. Jobs that are running finish on the old runner. You do not need to do anything.
