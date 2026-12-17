+++
kind = "fixed"
+++
If a build fails `validation.volumeHasSource` or reports a new `security.nonRoot` finding, fix the volume source or container `runAsUser` setting. A pod volume with no source now fails the build under the always-on validation check `validation.volumeHasSource`, because the Kubernetes API server rejects sourceless volumes at deploy time. Previously, `reliability.volumeHasSource` reported sourceless volumes as warnings unless `scorecard.maxDefaultLevel` was `"error"`, and checked only Deployments, StatefulSets, and DaemonSets; `validation.volumeHasSource` now checks Jobs and CronJobs as well. A volume source whose fields are all `null` still collapses to unset, so write a literal `{ }` for an intentionally empty source or wrap helper output in `kix.keep`.

The scorecard rule `security.nonRoot` now uses the same check as the `runAsRoot` control of `podSecurity.approve`. It reports any container whose `runAsUser` resolves to `0`, even when `runAsNonRoot = true` (a combination the kubelet refuses to start), and passes any container with a non-zero `runAsUser`, even when `runAsNonRoot = false`.
