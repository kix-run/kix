+++
kind = "security"
packages = ["experimental/rocketchat"]
cve = ["CVE-2026-162163", "GHSA-c4hh-x6mf-88r9"]
workaround = "Set the rocketchat options image.tag to 9.1.3 and image.digest to sha256:3026b78567d4795a9f61e422b632e3b35e671813cd35aa6264b56f66590670cf."
+++
`rocketchat` now runs Rocket.Chat 9.1.3 instead of 9.1.2. Rocket.Chat 9.1.3 fixes CVE-2026-162163, a critical security issue in the Meteor framework. Someone without an account could read a user's password reset token, set a new password, and log in as that user, including as an administrator. Attackers already use this, so upgrade immediately. Turning off password reset or using two-factor authentication does not prevent it. Upgrading does not remove an attacker who already has access. If people you do not trust could reach your server, review its administrator accounts and recent password changes. Then reset the passwords and two-factor authentication of privileged users, and revoke their sessions and personal access tokens. The first deploy restarts Rocket.Chat once and disconnects everyone until the new pod is ready.
