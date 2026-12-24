+++
kind = "added"
packages = ["experimental/glitchtip"]
+++

Kix can now run GlitchTip, an error tracker that applications report to with the Sentry SDKs. `packages.experimental.glitchtip` runs GlitchTip 7 on a PostgreSQL database, keeps uploaded files in an S3 bucket or on a volume, and can use a Valkey and a mail server. Sign-up is closed, and a secret can name the first administrator. With a bucket it runs two pods from the availability level `pod` on.
