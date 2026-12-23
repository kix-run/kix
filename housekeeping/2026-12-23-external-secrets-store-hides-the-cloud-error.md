# 2026-12-23 · `kix/packages/experimental/external-secrets` · When AWS refuses a SecretStore's credentials, the deploy shows only "unable to validate store".

Neither the condition of the SecretStore nor an event gives AWS's reason, such
as a missing role or a trust policy that does not match. Only the log of the
external-secrets controller has it. The user of `kix deploy` sees no hint to
look there. A `hint` on the readiness rule could name the log.
