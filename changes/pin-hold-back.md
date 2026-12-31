+++
kind = "added"
cli = ["kix pin set --hold-back"]
library = ["kix.pins"]
+++
`kix pin set <namespace>/<instance> --hold-back "<reason>"` records why an instance stays on an older version than its package has. One reason holds every image of the instance, and it stays when the pin moves. `--hold-back ""` clears it. A pin file with a reason declares version 3, which Kix 0.16 and earlier cannot read. Every other pin file stays readable for them.
