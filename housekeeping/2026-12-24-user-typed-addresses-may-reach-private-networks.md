# 2026-12-24 · `kix/packages` · Packages that call addresses their users type in may reach private networks.

`n8n` and `rocketchat` open their egress with `to = "world"`. That target
leaves out the cluster but allows private addresses outside it, such as an
office network, and on some setups a cloud's metadata server. A user of the
application can therefore reach them, with an n8n workflow or a link that
Rocket.Chat previews. The target `to = "internet"` allows public addresses
only, and `glitchtip` uses it. Judge each package on its own: a site may
rely on private addresses today, and Harbor's core and jobservice need them
for private registries.
