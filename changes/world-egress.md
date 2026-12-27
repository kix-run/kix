+++
kind = "added"
library = ["kix.operandPolicy"]
+++
`kix.operandPolicy` takes `worldPorts`, a list of the TCP ports that the selected pods reach outside the cluster. Use it for a port that comes from an instance's settings, such as the port of an object store or a mail server. Kix's packages now use it, and their network policies stay the same.
