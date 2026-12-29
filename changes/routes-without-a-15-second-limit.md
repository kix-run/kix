+++
kind = "fixed"
packages = ["experimental/filebrowser", "experimental/metabase", "experimental/rocketchat", "experimental/vaultwarden"]
+++

The routes of `filebrowser`, `metabase`, `rocketchat`, and `vaultwarden` set no limit on how long a request takes. Behind Envoy Gateway, a download or a question that took more than 15 seconds was cut off. To set a limit, use `ingress.timeouts.request` on the instance.
