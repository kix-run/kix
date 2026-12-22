+++
kind = "silent"
packages = ["experimental/n8n"]
+++
If your workflows use the MongoDB, MongoDB Chat Memory, or MongoDB Atlas Vector Store node, upgrade the MongoDB server to 4.4 or later before you upgrade `n8n` (`packages.experimental.n8n`). These nodes in n8n 3.7.4 use a newer MongoDB driver that cannot connect to MongoDB 4.2 or earlier, so they fail with `MongoServerSelectionError`. The nodes in n8n 3.6.6 could still connect to MongoDB 4.2.
