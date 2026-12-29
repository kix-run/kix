+++
kind = "fixed"
packages = ["valkey"]
+++
A `valkey` pod whose volume is full, or that cannot write to it for another reason, now keeps running and still answers reads. Until now its liveness probe failed, so Kubernetes restarted the server again and again, and reads stopped too. The pod still becomes unready, and Valkey still refuses writes until there is space again. With Sentinel, a primary with a full volume still loses its role to another pod, because Sentinel counts it as down. The next deploy replaces each Valkey pod once. Without Sentinel, that is a short outage.
