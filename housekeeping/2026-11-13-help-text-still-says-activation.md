# 2026-11-13 · `cli/kix-cli/src/commands/deploy/observer.rs` · Deploy output still says "activation" for a deploy record.

The finished deploy prints `activation '<name>' → Superseded` and `activation '<name>' → Active` (`DeployEvent::Finalized`), an internal word the help text and other messages no longer use.
