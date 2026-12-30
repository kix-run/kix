+++
kind = "fixed"
+++
A custom resource of a kind that declares no readiness rule is now ready when its status has neither a `Ready` nor an `Available` condition. Before, it was ready only until its controller wrote another condition, such as `Accepted` on an Envoy Gateway `Backend`. A deploy that checked it later waited until the time limit and failed, and `kix status` showed it as not ready. Kix can therefore call a resource ready when its status says nothing Kix can read. If a deploy must wait for such a resource, declare `readiness` for its kind.
