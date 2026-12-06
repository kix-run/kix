+++
kind = "changed"
+++
Errors for a removed command, flag, argument, or environment variable now match the format of other Kix errors. The error line shows the error code (such as `[K6054]`) and what was removed, and a `help:` line shows what to use or do instead. Previously, Kix printed the whole message on one `error:` line.
