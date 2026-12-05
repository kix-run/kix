+++
kind = "changed"
+++
Kix output now says "deploy record" instead of "activation" when a deploy finishes, when a rollback refuses a build of another cluster, and when reading or writing a deploy record fails. The "Not checked by the dry run" lines now use the right verb for their count, such as "2 objects are in a Namespace created by this deploy". The Markdown plan no longer prints `?` as the version of the cluster-level resources.
