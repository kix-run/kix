---
name: writing-messages
description: Write or rewrite text a Kix user reads, such as an error, warning, deploy advice, CLI output, a change record, or a docs passage. Use it before you add or change any such text, and before you open a pull request that does. It gives messages Adam has approved as models, the few rules they share, the steps to write one, and the checks that every claim is true in the code.
---

# Writing messages people understand

Agents write messages from what they know: every fact at hand is true, so
every fact goes in, and the text ends up describing the system instead of
answering the person reading it. Start instead from the reader's moment, and
copy the shape of the approved messages below. `CLAUDE.prose.md` still
applies.

## Who reads

A cluster author who ran `kix deploy` or `kix check`, or a package author
building a package, often in the middle of a failure, reading one line of
output. They know Kubernetes and Kix's public API: instances, `deps`, parts,
contracts, and change IDs such as `[K1234]`. They do not know how Kix works
inside. They want to know what is wrong and what to type next.

## Approved examples

Adam approved these. Placeholders are filled with example values. The
numbers refer to the review list in which Adam chose them. When Adam approves
or corrects another message, add it here.

Build errors:

- 552:
  > kix.expose sets both `service` and `paths`, which are mutually exclusive. Keep `service` to route all traffic to one Service part, or keep `paths` to route by URL path, and remove the other.
- 468:
  > importChart (loki): `get "ConfigMap" "loki-runtime"` matched no resource rendered by the chart. Pass the kind and name of a resource the chart renders, or call `find` when the resource is optional (`find` returns `null` if it is missing).
- 626:
  > `replicas` is 2, but `clustered = true` requires an odd number of at least 3. Clustered JetStream needs at least 3 servers to form a majority quorum, and an even count tolerates no more server failures than the next lower odd count. Set `replicas` to an odd number of at least 3 (such as `3`, which tolerates 1 lost server, or `5`, which tolerates 2).
- 620:
  > PostgreSQL database and role name "analytics-reporting-warehouse-..." is 71 bytes long, over PostgreSQL's 63-byte limit. DB Operator names both "<namespace>-<instance>", so Kix rejected this Database. Shorten the instance name or use a shorter namespace name so "<namespace>-<instance>" is at most 63 bytes.
- 613:
  > `settings.s3_api.s3_region` is `null`, which removes the S3 region from `garage.toml`. Garage requires `s3_region` to start, and applications need it to sign S3 requests. Set `settings.s3_api.s3_region` to a region name (such as `"eu-west-1"`), or remove `s3_api.s3_region` from `settings` to use the default (`"garage"`).
- 680:
  > deps.dbOperator is missing out.crds (for example, because it uses kix.mkImport instead of packages.experimental.db-operator), so Kix cannot create the DbInstance resource. Point deps.dbOperator at a packages.experimental.db-operator instance: deps.dbOperator = ref.<namespace>.<instance>.
- 378:
  > envoy-gateway provides Gateway API v1.1.0, but this instance requires v1.2.0 or later. Upgrade the cluster's Gateway API CRDs to v1.2.0 or later, then update `out.version` on envoy-gateway to match.
- 474:
  > kix.toml [versions] assigns cluster 'prod' to input `kix-stable`, but input `kix-stable` is missing from flake.nix. Add `inputs.kix-stable.url = "github:kix-run/kix/v<version>";` to flake.nix, then run `kix upgrade kix-stable` to lock it.

Warnings:

- 487:
  > Outbound rules for external traffic (`0.0.0.0/0` and `::/0`) also allow connections to cluster nodes because `cluster.network.nodeCidrs` is empty, so Kix could not exclude node IPs. Set `cluster.network.nodeCidrs` to your cluster's node IP ranges.
- 532:
  > This instance requires cluster.capabilities.gpu = true, which is not set in the cluster definition. Kix built the instance without checking whether the cluster supports this capability. Set `cluster.capabilities.gpu = true;` in the cluster definition if the cluster supports it, or `false;` if it does not.

CLI:

- 323:
  > 'prod' is bound to a different `kube-system` namespace UID. Either Kix is connected to the wrong Kubernetes cluster, or the cluster for 'prod' was deleted and recreated.
- 52:
  > warning: could not check CustomResourceDefinition certificates.cert-manager.io for custom resources left on the cluster: forbidden. Kix skipped this check and continued, so the plan will not warn if custom resources for certificates.cert-manager.io remain after `--prune`. Grant this account `get` permission on CustomResourceDefinition certificates.cert-manager.io and cluster-wide `list` permission on its custom resources (or fix the error above), then run the command again.
- 75:
  > could not delete unused PackageInstanceRevision objects; the next deploy or `kix gc` will delete them

A draft from a test run, not yet approved by Adam, shows a fix with two
cases. Give each case its own sentence, starting with "If":

> kix.expose no longer takes `partName`, and this call sets `partName = "web"`.
> Fix: If this is the package's only route, remove `partName`. If it publishes a second route, replace `partName` with `route = "admin";` and add `options.admin.ingress = kix.options.ingress;` to the package.

## What the examples share

- **The shape is what is wrong, naming the object, then what to do.** Add a
  reason only when the reader needs it to act or to trust the fix (626, 613).
  A message can be long when the reader needs every part of it (626).
- **Name the object.** Kind and name, or the option path. Never "something",
  "the workload", or "the dependency" when the code knows which one.
- **Give the exact fix:** the option, the command, the line to add or delete.
- **An error does not say that Kix stopped.** The reader can see that it
  stopped. Cut "Kix stopped the build", "Kix stopped evaluation", and "Kix
  stopped before changing the cluster". A warning does say what Kix skipped or
  assumed, because the run goes on (52, 532).
- **Kix does not talk about itself** unless the sentence needs it as the
  subject of something only Kix does: "so Kix cannot create the DbInstance
  resource" (680). Write "Garage requires `s3_region` to start", not "so Kix
  cannot build the Garage configuration".
- **Repeat a noun rather than leave a reference unclear.** "assigns cluster
  `prod` to input `kix-stable`, which is missing from flake.nix" makes the
  reader work out what "which" means. Write "but input `kix-stable` is
  missing from flake.nix" (474). Repetition that removes doubt is good.
- **Tell events in the order they happened.** No sentence that folds back on
  itself.
- **Leave out internals.** Leave out how Kix works inside, Kix's reasoning,
  what Kix cannot tell unless it changes the action, and anything the reader
  can see elsewhere in the same output.

## Rejected drafts

These read badly, and show what to avoid:

- "A deploy that fixes the cause of a crash no longer fails on the crash it
  fixed." The sentence folds back on itself, and the reader cannot tell which
  crash or which fix.
- "Pod supabase-auth-6d8f9 failed before this deploy changed something the
  workload depends on." "Something" and "the workload" hide names the code
  knows, and the reader has to rebuild the order of events.
- "Single sign-on is on whenever the dependency is wired, so the helper does
  not need the package's options." It defends the design in internal words
  ("wired", "the helper"). The reader only needs to know what to delete.
- A deploy failure rewritten as seven sentences: what was skipped, how long
  Kix waited and why, what Kix cannot tell, two possible causes. It answered
  every question a reader might ask, and claimed things the code did not
  know. The short original was better.

## How to write one

1. **Picture the reader's moment** in one sentence: what they just did and
   what they are wondering. Write the message that answers that person.
2. **Check what the code knows** where the message is built. Every claim
   must be true on every path that reaches that line. If the reader needs a
   fact the code does not have, pass it in, or record a housekeeping entry.
3. **Render it as the reader sees it.** Follow the message to where it is
   printed (see "How each kind of message is printed" below). Later code can
   add a prefix or sentences to it, and the reader sees all of it together.
   Do not repeat what the same output already shows nearby.
4. **If the story is not true in the code, stop.** When the message you need
   cannot be made true, because the code does not know when something
   happened or the behaviour itself is wrong, the problem is in the code, not
   in the wording. Follow `CLAUDE.md` § Fixing bugs: write up the options in
   the pull request description or a housekeeping entry. Until the code
   changes, say only what is certainly true, even if that is less helpful.
5. **Write it to match the examples** and the rules they share, above.
6. **Run the checks** below, then the tests again, because some tests check
   message text word for word.
7. **Show it in the pull request.** For an important message, such as a
   refusal that stops a deploy or a build, put it in the pull request
   description as it appears on screen, before and after your change. A new
   message has only the after.

## How each kind of message is printed

Read the code that prints a message rather than guessing the layout.

- A build error from the Nix library goes through `kix/lib/core/error.nix`,
  and the CLI prints it as `[K1234] <instance> (<package>):`, leaving out
  the package for a package outside Kix. The `dependency` and `fix` fields
  of the error print on lines of their own, as `Dependency:` and `Fix:`.
- A deploy failure goes through the scheduler
  (`cli/kix/src/cluster/scheduler/`), which can add sentences of its own, and
  the deploy summary prints it under the object it belongs to.
- The `Dependency:` line names the dependency's argument, but the message
  still has to say whose field it means (`out.from` on deps.smtp), so name
  it in the message too.

## The checks

Run these with subagents, on the message as the reader sees it.

- **Fact check**, for every new or reworded error or warning. Spawn one
  subagent (model `opus`) with the message and the code that builds and
  prints it. Give it the code as it will be after your change, and say which
  parts are planned. Ask it to list each claim and the line of code that
  makes it true on every path, or "unsupported". Fix or delete each
  unsupported claim.
- **Cold read**, for a message that stops a deploy or a build. Ask a
  subagent (model `sonnet`) with no context what is wrong, what it would do
  next, and which sentence it could do without.

If you change the message after either check, run both checks again on the
final text, with new subagents.
