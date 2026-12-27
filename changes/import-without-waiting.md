+++
kind = "added"
library = ["kix.mkImport"]
+++
`kix.mkImport` takes `waitFor = "existence"`. A deploy then checks that the imported object exists and does not wait until it is ready, so an application can be released while a service it uses is down. Without the setting a deploy waits as before.
