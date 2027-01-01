+++
kind = "silent"
cli = ["kix deploy", "kix plan"]
+++
A deploy that takes over an object installed by Helm, `kubectl apply`, Flux, or Argo CD now removes each field that tool set and the build does not. Before, such a field stayed on the object for good, so a container under another name kept running beside the build's own. `kix plan` lists each field that goes under **Adopts**, without its value, and a deploy stops when it would remove a field its plan did not list. Before you take over an object, read that list and set each field you want to keep in the cluster definition. Fields set by anyone else, such as `kubectl edit`, `kubectl create`, or an autoscaler, stay. Objects that Kix already deploys do not change.
