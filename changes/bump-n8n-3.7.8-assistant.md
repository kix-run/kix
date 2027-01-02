+++
kind = "changed"
packages = ["experimental/n8n"]
+++
When you ask the n8n Assistant to test an Agent, or report a problem with an Agent to it, the Assistant can now run the Agent with its real tools and credentials, so the run can send messages or change data in other services. This happens in `n8n` (`packages.experimental.n8n`) from n8n 3.7.8 on, when n8n's safe testing feature is off for your user. Upstream says that it is off for almost everyone. In n8n 3.7.7 such a test returned an error and ran nothing. Tools that need an approval still ask for it. When safe testing is on, n8n still simulates the test.
