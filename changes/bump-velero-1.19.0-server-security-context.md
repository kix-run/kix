+++
kind = "changed"
packages = ["experimental/velero"]
+++
The `velero` server container now drops all Linux capabilities, disallows privilege escalation, and uses the `RuntimeDefault` seccomp profile, as Velero's own install does from 1.19. If a plugin you add through `extraPlugins` needs a capability in the server, add it back through instance `partsOverlays`.
