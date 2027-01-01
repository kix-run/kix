+++
kind = "fixed"
library = ["kix.interface", "consumers"]
+++
A consumer cluster builds again when its platform runs a newer Kix. The platform's interface file listed every cluster capability, also those the platform does not set. An older Kix stopped with `The option 'cluster.capabilities.<name>' does not exist` on a capability that was new to it. The file now leaves out each capability without a value, so its content changes once, and `kix status` says that the consumers' copies are out of date. They keep working until you replace them.
