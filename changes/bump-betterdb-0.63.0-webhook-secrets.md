+++
kind = "fixed"
packages = ["experimental/betterdb"]
+++
Editing a webhook in `betterdb` no longer replaces its secret with the masked value that the form shows. If you edited a webhook that has a secret before this upgrade, enter the secret again, because BetterDB cannot restore the old one. Clearing one session of an AI agent cache also no longer deletes other sessions whose names start with the same text, such as `user-10` when you clear `user-1`. With a license, a migration in command mode no longer loses keys when the source cluster fails over or moves slots during the copy, and it keeps the expiry of single hash fields.
