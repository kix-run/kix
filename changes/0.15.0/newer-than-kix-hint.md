+++
kind = "changed"
+++
Three refusals now say what to do when you want a newer Kix on only some clusters, or a nightly build that was just published. When an input in `[versions]` pins a newer Kix than `kix`, the error links the guide to keeping clusters on different versions of Kix. When `kix upgrade <input> --to <version>` would pass `kix`, it names the `kix upgrade --to <version>` command and links the same guide. When `kix self install` or `kix upgrade --to` asks for a nightly build that the release index does not list yet, the message says to run the command again later if kix-run/kix-nightly has it.
