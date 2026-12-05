+++
kind = "changed"
cli = ["kix plan", "kix deploy", "kix rollback", "kix diff"]
+++
The line for an object a deploy replaces now reads `<object> will be deleted and recreated because <fields> cannot change in place.` It no longer says that Kubernetes refuses the change, because for a custom kind the refusal comes from its controller.
