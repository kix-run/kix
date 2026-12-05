# 2026-10-04 · `kix/packages/falco` · Nobody has checked that Falco starts with `perf_event_paranoid` at 3 or above, or on SELinux-enforcing nodes.

`clusters/test-falco.nix` deployed on kind on 2026-10-04 (kernel 6.12), so the capability set opens the modern BPF probe under a pod's seccomp profile. Still unproven: behaviour with `perf_event_paranoid` at 3 or above, and SELinux-enforcing nodes without `privileged`. The kind host used on 2026-12-05 has `perf_event_paranoid` at 2 and no SELinux, so it cannot settle either.

Checked on kind, 2026-12-05: the CRI engine fills `k8s.pod.name`. Alerts carried it only once the package set `append_output: [ { suggested_output: true } ]`, which it now does.
