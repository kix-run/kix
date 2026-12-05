+++
kind = "fixed"
+++
When a deploy times out waiting for an imported object, the error now gives the last status Kix saw, such as "Service exists, waiting for ready endpoints". It no longer says the object was not found when it exists but is not ready.
