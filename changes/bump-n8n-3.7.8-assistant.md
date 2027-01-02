+++
kind = "changed"
packages = ["experimental/n8n"]
+++
When you ask the n8n Assistant to test an Agent, the test can now call the Agent's real tools with your real credentials, so it can send messages or change data in other services. This happens in `n8n` (`packages.experimental.n8n`) from n8n 3.7.8 on, when n8n's safe testing feature is off for your user. In n8n 3.7.7 such a test returned an error and ran nothing. Tools that need an approval still ask for it. When safe testing is on, n8n still simulates the test.
