+++
kind = "fixed"
packages = ["experimental/filebrowser"]
+++

`filebrowser` starts on a new volume whose top folder belongs to root, shows an empty folder instead of `404` before the first upload, and applies `tokenExpirationTime` also when `users` is empty. It makes two photo previews at a time instead of four, and its default memory limit rises from 256Mi to 1Gi, because the previews of three large photos ran out of memory. The pod restarts once, and the first start can take longer while Kubernetes sets the group of the files on the volume.
