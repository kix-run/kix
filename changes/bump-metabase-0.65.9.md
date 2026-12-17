+++
kind = "fixed"
packages = ["experimental/metabase"]
+++
`metabase` runs Metabase 0.65.9, which fixes bugs from 0.65.8 and earlier. A question on a nested field that comes from a join or an earlier query stage no longer compiles to a column that does not exist. MCP tools declare only their required arguments, so clients such as Claude Code can call them. Cancelling or failing a Metabase Cloud migration restarts the scheduler instead of leaving it stopped. Unsubscribing from a subscription asks for confirmation, and previews no longer contain unsubscribe links. The new version adds nothing to the application database, so going back to 0.65.8 is a plain deploy of the previous package.
