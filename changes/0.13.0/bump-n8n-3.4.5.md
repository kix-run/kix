+++
kind = "fixed"
packages = ["experimental/n8n"]
+++
`n8n` (`packages.experimental.n8n`) moves from n8n 3.4.4 to 3.4.5, and the task-runner sidecar moves with it. n8n 3.4.5 fixes Always Output Data on nodes such as Filter. In 3.4.4, when no item passed the filter, the node sent no empty item, so the next node did not run. n8n 3.4.5 adds no database migrations, so you can go back to 3.4.4 by deploying the previous package.
