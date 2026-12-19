# loki: Grafana Loki in single-binary mode: one pod with its logs on a
# volume or in an S3 bucket, or with a bucket, three pods that share the
# work.
#
# Each StatefulSet pod runs every Loki component in one process. One pod
# keeps its write-ahead log on the claim it gets through the `storage`
# dependency. Without an `s3Bucket` dependency it keeps its TSDB index and
# chunks there too. With one, it writes them to the bucket, and the claim
# keeps only the write-ahead log, the index Loki is still building or has
# downloaded, and the compactor's and ruler's working files. With a bucket
# and an availability level above `none`, three pods run, each on a claim
# of its own (see "Several replicas" below). root = the client Service.
#
# Dependencies:
#   storage (required with one replica)
#                          a persistent-volume-claim instance, mounted at
#                          /var/loki. Several replicas refuse it ([K9368])
#                          and take a claim per pod from `storage.size`.
#   storageClasses (optional)
#                          the class of each pod's claim with several
#                          replicas, when `storage.storageClassName` is null
#   s3Bucket (optional)    the `s3Bucket` contract
#                          (kix.contracts.experimental.s3Bucket), such as a
#                          garage-bucket instance. Loki stores its chunks and
#                          TSDB index in the bucket from the day
#                          `bucketFrom` names, and keeps its retention and
#                          delete requests there too. Requires `bucketFrom`.
#   prometheus (optional)  ServiceMonitor on Loki's /metrics and the
#                          alerts below
#   alertmanager (optional)
#                          where the ruler sends the alerts `rules` raise,
#                          an alertmanager instance
#   prometheusServer (optional)
#                          where the ruler writes the series `rules`
#                          record, through the provider's
#                          `out.remoteWriteUrl` (victoria-metrics-cluster)
#
#   instances.logs = {
#     storage = { package = packages.persistent-volume-claim; config.size = "20Gi"; };
#     loki.package = packages.experimental.loki;
#   };
#
# Logs in a bucket, for long retention or to survive losing the claim:
#
#   instances.logs = {
#     storage = { package = packages.persistent-volume-claim; config.size = "5Gi"; };
#     logs-bucket = {
#       package = packages.experimental.garage-bucket;
#       deps.accessKey = ref.logs.logs-bucket-key;
#     };
#     logs-bucket-key = { package = packages.secret; config = { ... }; };
#     loki = {
#       package = packages.experimental.loki;
#       config = {
#         bucketFrom = "2026-12-16";
#         retention.period = "720h";
#       };
#     };
#   };
#
# The same, as three pods on a cluster at availability `pod` or higher:
# no `storage` instance, a claim per pod, and every period in the bucket.
#
#   instances.logs = {
#     logs-bucket = { ... };
#     logs-bucket-key = { ... };
#     loki = {
#       package = packages.experimental.loki;
#       config = {
#         bucketFrom = "2024-01-01";
#         storage.size = "5Gi";
#       };
#     };
#   };
#
# Loki reads the bucket's URL, name, region, and path style from the
# dependency's `out`. Its S3 client takes the key from the
# AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY variables, which the package
# sets from the dependency's Secret, so the key is never written to the
# ConfigMap. A change to a Kix-rendered key restarts the pod; a new key in
# a `secret-ref` Secret takes effect at the next restart.
#
# A bucket on a Service in the cluster, such as garage-bucket's, gets the
# egress Kix derives from `out.url`. A bucket outside the cluster gets the
# policy `<name>-object-storage`, to the world on the URL's port. Loki
# cannot start while the bucket is unreachable: the pod stays unready, and
# after about five minutes the compactor's delete request store gives up
# ("init compactor: failed to init delete store") and the container
# restarts, until the bucket answers. On kind, with an S3 store in a
# container outside the cluster and Cilium denying by default, Loki stored
# a line in it and read it back from a new claim; without the policy it
# failed this way.
#
# `bucketFrom` is the first day, in UTC, whose logs go to the bucket. Loki
# keeps one schema period per store (`schema_config.configs`): the
# filesystem period from 2024-04-01, and the bucket period from
# `bucketFrom`. A query for an earlier day reads the claim, and a query for
# a later day reads the bucket. Loki applies retention to both.
#   - A new instance: any date up to the day of the first deploy. A date on
#     or before 2024-04-01 drops the filesystem period, so nothing is ever
#     stored on the claim's chunk directory.
#   - An instance that already holds logs on its claim: a date after the
#     deploy, at least tomorrow in UTC. Logs from before that day stay on
#     the claim and stay readable until retention removes them. Loki does
#     not copy them to the bucket. A date in the past hides the logs on the
#     claim from that day on, and Loki reads that part of the store from
#     the bucket, where it finds nothing.
# The build cannot tell a new instance from an old one, so it asks for the
# date rather than guessing. A Loki instance whose namespace gains an
# instance with the `s3Bucket` alias binds it as this dependency, and the
# build stops until the instance sets `bucketFrom`. Give a bucket meant for
# something else another alias.
#
# The `bucket-guard` init container (bucket-guard.py) checks the claim,
# which the build cannot see. At the first start with a bucket, it refuses
# a `bucketFrom` on or before a day for which the claim holds filesystem
# index. It records `bucketFrom` on the claim (`/var/loki/bucket-from`),
# and later refuses a different date when the recorded one or the new one
# has begun. Its log names the date to set. It also records
# `tenants.enabled` (`/var/loki/tenants-enabled`) and refuses a change of
# it, and its log says how to change it anyway. A refused pod stays in
# `Init:Error`, then `Init:CrashLoopBackOff` as Kubernetes retries it, and
# the StatefulSet does not replace a pod that is not
# ready: after correcting the setting and deploying, delete the pod. A new,
# empty claim accepts any date and either tenants setting, so changing
# them at the same time as losing the claim goes unnoticed. On kind, a
# claim holding today's filesystem index refused yesterday's date and took
# tomorrow's; a recorded future date moved to a later one, and then to
# today, which was refused.
#
# Never give Loki's bucket a lifecycle rule that expires objects by age,
# such as garage-bucket's `lifecycle.expireAfterDays`. Such a rule deletes
# index files and the cluster seed that Loki keeps for as long as the
# store lives, and queries then fail. The compactor deletes expired chunks
# itself. The build refuses an s3Bucket dependency whose `out` reports an
# expiry (`expireAfterDays` set, [K1846]). It cannot see a rule on a
# kix.mkImport that leaves the field out, so that is accepted and the
# warning still applies.
#
# The key must read and write the bucket: Loki reads and writes chunks and
# its index there, and the compactor deletes them. The build refuses an
# s3Bucket dependency whose `out.permissions` sets `read` or `write` to
# false ([K4119]), such as a read-only garage-bucket instance. A
# kix.mkImport that leaves `permissions` out is accepted.
#
# Retention: `retention.period` keeps every stream for that long (7 days by
# default). `retention.streams` keeps the streams that match a selector
# for another period, such as audit logs for a year. The compactor deletes
# what has expired every `compactor.apply_retention_interval`, on the
# claim or in the bucket.
#
# Sizing the claim: without a bucket, size it for the ingest rate times
# the longest retention period. With a bucket, the claim holds no chunk
# that Loki has flushed, so a few GiB is enough at any retention. It holds
# the write-ahead log, up to two hours of ingest by default
# (`ingester.chunk_max_age`), the index Loki is building, a cache of the
# index it has downloaded, and the compactor's working copy of the index.
#
# Losing the claim, with a bucket: delete the claim and the pod, and deploy
# again. Loki starts on an empty claim and reads from the bucket every
# chunk it flushed. With a bucket, `ingester.wal.flush_on_shutdown` is on
# (settings may turn it off), and the pod has 120 seconds to stop, so a
# pod that stops normally flushes every chunk and uploads its index first.
# On kind, a pod holding one million lines in 200 streams stopped in 2
# seconds and the next one was ready 64 seconds later, well inside the 180
# seconds a deploy waits for a workload. If the bucket is unreachable while
# the pod stops, the flush fails until Kubernetes kills the pod at 120
# seconds; the unflushed lines stay in the write-ahead log on the claim,
# and the next pod replays them and flushes them once the bucket answers.
# On kind, with Garage scaled to zero, the stop took 121 seconds and the
# line read back after Garage returned.
# A pod that does not stop normally (a lost node, a forced delete) loses
# what it had not flushed: lines from the last two hours at most, and the
# index for the current 15 minutes, which Loki uploads at each 15-minute
# rotation. To keep those before a forced delete, call `POST /flush` on
# Loki's HTTP port and wait for the next rotation. On kind, a line pushed
# with no `/flush`, a normal pod delete, and a deleted claim: the bucket
# went from 0 to 3 objects as the pod stopped, and the new claim read the
# line back. Without a bucket, losing the claim loses every log.
#
# Tenants: with `tenants.enabled`, Loki requires an X-Scope-OrgID header
# on every request (`auth_enabled`) and keeps each tenant's logs apart.
# Without it, Loki stores and reads everything as the tenant `fake`. A store
# must be read with the setting it was written with, or its logs are not
# found. The header names a tenant and authenticates no one, so network
# policy stays the access control. `tenants.overrides.<tenant>` sets one
# tenant's limits, retention included, in Loki's runtime config file
# (ConfigMap `<name>-runtime`, `runtime_config.file`). Loki rereads that
# file every 10 seconds, so a change takes effect without a restart, and
# the pod template carries no checksum of it. The retention periods there
# get the same whole-day checks as `retention`. The first override, and
# each tenant's first rules below, add a volume to the pod, so that deploy
# restarts it. The health check names a tenant when tenants are on.
# Changing `tenants.enabled` on an instance that holds logs hides them.
# With a bucket, `bucket-guard` refuses the change (above); without one,
# nothing refuses it. On kind, with tenants on, a line pushed as one
# tenant could be read as that tenant only, and as both together with
# `querier.multi_tenant_queries_enabled`. A query without a tenant was
# refused.
#
# Rules: `rules.<tenant>.<file>` holds rule groups. Each tenant's files are
# a ConfigMap (`<name>-rules-<tenant>`) mounted at
# /etc/loki-rules/<tenant>, and the ruler reads them from there
# (`ruler.storage.type = "local"`) and rereads them every minute, without
# a restart. Without that setting Loki would apply `common.storage` to the
# ruler, which with a bucket means rules in the bucket. The ruler keeps its
# rule copies and its remote-write log on the claim, each pod on its own.
# An alerting rule goes to the alertmanager dependency: the alertmanager
# package's Service is headless, so the ruler finds its pods by DNS SRV
# record (`http://_web._tcp.<service>/`). A recording rule goes to the
# prometheusServer dependency's `out.remoteWriteUrl`. Egress to both is
# derived from those addresses. The build refuses an alerting rule with no
# alertmanager and no `settings.ruler.alertmanager_url`, and a recording
# rule with no `out.remoteWriteUrl` and no
# `settings.ruler.remote_write.clients`. It checks each file's shape, and
# leaves the LogQL in `expr` to Loki, which refuses a file it cannot parse
# when it loads it. An alertmanager provider that names only
# `out.serviceUrl`, such as a `kix.mkImport`, gets its alerts at that URL
# without DNS discovery. Without rules, the dependencies change nothing. On kind,
# under default deny, an alert reached the Alertmanager's API, and a
# recorded series reached a victoria-metrics-cluster.
#
# Taking over a bucket another Loki wrote: restate its schema periods in
# `settings.schema_config.configs`, set `bucketFrom` to the start of the
# first, and set `tenants.enabled` as that Loki ran. With no filesystem
# period, periods before `bucketFrom` may be TSDB periods in the bucket, and
# any index prefix is accepted. Start with `retention.period = "0s"`, and
# set the real retention once both read the same logs. Stop the old Loki's
# write path before removing the rest of it, so its ingesters flush and
# upload their index while they can still reach the bucket. On kind, Loki
# 3.5.12 wrote logs from a day back to a minute ago into a Garage bucket
# under the prefix `loki_index_`, once with tenants off and once as two
# tenants. Each time this package, Loki 3.7.11, read the lines back from a
# new claim, each tenant only its own, and still read them after
# retention was turned on (720h) and the compactor had applied it once
# (`clusters/test-loki-takeover/`).
#
# Several replicas: with an s3Bucket dependency, the StatefulSet runs
# `kix.availability.pick availability { none = 1; pod = 3; node = 3;
# zone = 3; }` pods. Without a bucket it runs one, and the StatefulSet
# carries a ceiling of `none`, because its chunks would sit on one
# ReadWriteOnce claim that a second pod cannot read. Kix derives the
# topology spread and a PodDisruptionBudget that lets one pod stop at a
# time. With three pods:
#   - Each pod mounts a claim of its own from `volumeClaimTemplates`
#     (`data-<name>-<n>`), of `storage.size`, of the class
#     `storage.storageClassName` names, or else the class of the optional
#     `storageClasses` dependency, or else the cluster's default class. The
#     build refuses a `storage` dependency ([K9368]). A one-pod instance
#     refuses a missing one instead ([K2838]): the dependency is optional
#     to Kix only so that three pods can go without it, so Kix no longer
#     adds a claim from `availablePackages` on its own.
#   - The pods find each other over memberlist gossip on port 7946,
#     joining through the headless Service, which lists pods before they
#     are ready (`publishNotReadyAddresses`) so that a starting pod can
#     join. Every ring (ingester, distributor, compactor, ruler, scheduler)
#     uses it. The ingester ring keeps each stream on 3 ingesters
#     (`common.replication_factor`), so every pod's ingester holds every
#     stream and pushes go on while one pod is down; a push needs two. The
#     other rings keep Loki's own factors: 2 for the scheduler, 1 for the
#     compactor, whose ring picks one owner. Each pod
#     advertises its own IP (`common.instance_addr` from the downward
#     API). `memberlist.rejoin_interval` is 1m: Loki's default of 0 never
#     rejoins a peer once gossip has marked it dead, so after a network
#     split each pod stays alone in its own ring. `memberlist.cluster_label`
#     is `<namespace>/<name>`, so that two Loki instances on one pod network
#     refuse each other's gossip instead of merging their rings.
#     loki-microservices adds its package name to the label, so its pods
#     under the same instance name keep a ring of their own too.
#   - Kix derives a policy that lets the pods of one StatefulSet reach
#     each other on every port, so gossip and gRPC (9095) between them pass
#     under default deny, with no policy of this package's own.
#   - The health check (`healthCheck.enabled`) also resolves the headless
#     Service to every pod's address and reads each pod's
#     `loki_ring_members{name="ingester",state="ACTIVE"}`. It fails while a
#     pod sees fewer ingesters than there are pods: a pod alone in its ring
#     answers /ready but refuses every push. On kind under default deny it
#     passed with each pod seeing 3, through the policy Kix derived from
#     the probe's address.
#   - Every pod runs the compactor. Through the compactor ring, one pod at a
#     time compacts and applies retention
#     (`loki_boltdb_shipper_compactor_running` is 1 on it); the others
#     wait. This package does not set `compactor.horizontal_scaling_mode`,
#     which Loki marks experimental.
#   - The delete API is off (`limits_config.deletion_mode = "disabled"`,
#     locked; a tenant override that sets `deletion_mode` is refused).
#     Loki answers a delete request with 403. In Loki 3.7.11 every pod keeps
#     its own delete-request store: it reads the bucket's copy only when its
#     claim has none, and uploads its own copy every five minutes over the
#     others (pkg/compactor/deletion/delete_requests_db_boltdb.go). A
#     request reaches only the pod that took it, the compactor on another
#     pod never applies it, and each pod's querier filters deleted lines
#     with its own store only. On kind with deletes on, a request sent to a
#     pod that did not run the compactor stayed `received` and listed on
#     that pod only for six minutes, and the same query gave 3 lines or 0
#     by turns. Retention still deletes expired logs. Run one pod to use the
#     delete API.
#   - Rule groups are spread over the pods through the ruler ring
#     (`ruler.enable_sharding`, locked). Without it every pod would run
#     every rule, and each alert and recorded series would go out three
#     times. Each pod keeps the remote-write log of the groups it runs on
#     its own claim. On kind, one pod of three evaluated the test group, and
#     its alert reached the Alertmanager.
#   - The pods start together (`podManagementPolicy = "Parallel"`). One at a
#     time, each waited for the one before to be ready, about 70 seconds on
#     kind, close to the 180 seconds a deploy waits for a workload. Updates
#     still replace one pod at a time.
#   - A pod that stops normally flushes its chunks to the bucket
#     (`ingester.wal.flush_on_shutdown`), and leaves the ring.
#   - A pod that has not yet been ready waits until every ingester in the
#     ring is ACTIVE and heartbeating (`ingester.readiness_check_ring_health`,
#     Loki's default; dskit `Lifecycler.CheckReady`). After a pod is lost
#     without stopping normally (a lost node), its ring entry stays, so any
#     other pod that restarts stays unready until the lost pod returns or
#     its entry is removed with "Forget" on the `/ring` page of any pod.
#     Pushes still reach the unready pod's ingester through the ring; only
#     the Service skips it. The package leaves
#     `ingester.autoforget_unhealthy` off: with a StatefulSet the lost pod
#     comes back under the same name and its entry, and Loki's help says the
#     setting is for an instance that will not return.
#   - Each pod's distributor admits a third of a tenant's
#     `limits_config.ingestion_rate_mb` (`ingestion_rate_strategy` is
#     `global`, Loki's default: the rate is shared over the distributors in
#     the ring). A sender whose connection stays on one pod gets a third of
#     the rate; `ingestion_burst_size_mb` applies to each pod whole.
#   - At `zone`, Kix puts one pod in each zone and refuses a cluster with
#     fewer than three declared zones ([K1040]). The package does not set
#     Loki's zone-aware replication: with three pods and a replication
#     factor of 3, each pod already holds every stream.
#   - On kind, three pods on three workers under default deny: a pod
#     printed numbered lines while the node of one Loki pod was drained.
#     The evicted pod waited `Pending` for its node-bound claim, and all
#     5,892 lines read back through each of two pods. A deploy that changed
#     the config then restarted all three pods one by one, and all 22,743
#     lines read back.
#
# Moving one pod with a bucket to three:
#   1. If any period still uses the filesystem store, wait until retention
#      has emptied it, then set `bucketFrom` to 2024-04-01 or earlier.
#   2. Let pending delete requests finish. Three pods turn the delete API
#      off, and Loki then neither applies a request it has not processed
#      nor hides its lines in queries any more (the compactor processes
#      only `filter-and-delete`, and the querier gets no delete requests
#      while the mode is `disabled`), so lines a request hides reappear.
#      Wait until `GET /loki/api/v1/delete`, for each tenant, lists no
#      request as `received`; a request waits out
#      `compactor.delete_request_cancel_period` (24h) first.
#   3. Remove the `storage` instance and set `storage.size`.
#   4. Call `POST /flush` on the pod's HTTP port, and wait for the index
#      upload at the next 15-minute rotation (LokiIndexUploadFailing
#      quiet), so that the bucket holds every line even if the stop below
#      cannot flush.
#   5. Delete the StatefulSet (`kubectl delete statefulset <name> -n <ns>`).
#      The pod flushes again as it stops. The StatefulSet gains
#      `volumeClaimTemplates`, which Kubernetes cannot change in place, and
#      the old pod does not make way for the new ones by itself: a deploy
#      without the delete replaces the StatefulSet, but its controller
#      keeps trying to add the new claim to the old running pod, which
#      Kubernetes refuses, and the deploy fails after 180 seconds.
#   6. Deploy. Kix creates the StatefulSet with three pods on new claims,
#      and they read every log from the bucket.
#   7. Query lines from the minutes before the delete and check they read
#      back. Then `kix gc` deletes the old claim, which the plan lists as
#      holding data.
# Until step 7, the old claim holds what the pod had not flushed: its
# write-ahead log, which the new pods never replay, and the ruler's
# recorded samples not yet sent by remote write, which are lost in any
# case. The way back is to declare the `storage` instance again under its
# old name, set `availability = "none"`, delete the StatefulSet, and
# deploy: the one pod mounts the old claim and replays its write-ahead log.
# Going back from three pods to one takes the same steps the other way:
# delete the StatefulSet, declare the `storage` instance, set
# `availability = "none"`, and deploy. The per-pod claims
# (`data-<name>-<n>`) belong to the StatefulSet, so `kix gc` does not
# list them; delete them with kubectl. On kind, a pod printed numbered
# lines while three pods became one, and all 3,682 read back from the one
# pod on a new claim.
# On kind (steps 3, 5, 6, 7), the deploy took 80 seconds after the delete,
# a pod printed numbered lines throughout, and all 3,285 read back. Without
# the delete, the deploy failed as above; deleting that pod by hand let the
# three pods start, and all lines read back.
#
# Moving to loki-microservices, or back from it: both read the same bucket
# layout, so an instance on a bucket with no filesystem period keeps its
# logs when only its `package` and storage options change. Delete the
# StatefulSet, wait for the pods to stop, and deploy with `--prune`.
# Delete the old pods' claims before any later move: each holds a copy of
# the delete requests that a pod started on it uploads over the bucket's.
# Tested with three pods. The pods carry `app.kubernetes.io/component:
# single-binary`, and the Service `<name>` selects by it, so until the
# deploy changes that Service it sends nothing to the other package's
# pods. An instance last deployed by an older version of this package has
# a Service without the label: deploy it once first, which restarts its
# pods. The two cannot run side by side under one instance name: the
# headless Service, the PodDisruptionBudget, and the spread select every
# pod of the instance, the other package's too, because they follow the
# StatefulSet's selector, which Kubernetes cannot change. The header of
# loki-microservices gives the steps each way and what was tested on kind.
#
# Beside a workload whose own `storage` dependency is optional (Grafana),
# give Loki's claim another instance name and `aliases`, and wire
# `deps.storage = ref.<ns>.<claim>` as kix.modules.experimental.monitoring does.
# Otherwise both pods mount the one ReadWriteOnce claim.
# kix.modules.experimental.monitoring wires a claim for one pod, and
# none for three when `monitoring.loki.s3Bucket` names a bucket.
#
# `out`, the Loki contract (kix.contracts.loki):
#   out.serviceUrl  "http://<name>.<ns>.svc.<clusterDomain>:3100"
#   out.pushUrl     the same address: the one process takes pushes too
#   out.url { }     the same address, from the root Service
#   out.version     the Loki version `image.tag` names
#   out.tenants     { enabled; multiTenantQueries; }: `tenants.enabled`,
#                   and `settings.querier.multi_tenant_queries_enabled`
#
# The URLs are the base of Loki's HTTP API; a consumer appends the path
# (`/loki/api/v1/push`, `/ready`). With `out.tenants.enabled`, a consumer
# sends X-Scope-OrgID.
#
# Escape hatches:
#   settings       Loki's `config.yaml` keys, merged over `builtinConfig`
#                  in config.nix. A null removes an unlocked key, a list
#                  replaces the package's list whole, and the paths in
#                  `lockedPaths` there, and those tenants.nix and rules.nix
#                  set, fail evaluation. With a bucket, one schema period
#                  must start on `bucketFrom` and every later one must use
#                  the bucket. Every period before it must use the
#                  filesystem store, unless no period does.
#   extraArgs      flags after the package's own. The flags in `ownedFlags`
#                  in config.nix fail evaluation: Loki applies flags after the file, so
#                  each one would override a locked path.
#   env            container env, for `${NAME}` expansion in `settings`.
#                  With a bucket, the AWS key variables come from the
#                  dependency and env may not set them.
#   resources, partsOverlays, and each resource's `extra` for the rest.
#
# Alerts (PrometheusRule `<name>-alerts`, with metrics on and a prometheus
# dependency):
#   LokiDown                      critical  no target scraped, or the target down;
#                                           with several pods, fewer than two up
#   LokiPodDown                   warning   with several pods, one pod down
#   LokiRingMembersMissing        warning   with several pods, a pod sees fewer
#                                           ACTIVE ingesters in its ring than
#                                           there are pods, for 15 minutes
#   LokiIngestionRefusedDiskFull  critical  volume at `ingester.wal.disk_full_threshold`
#                                           (default 90%), every push refused;
#                                           with several pods, two volumes there
#   LokiPodDiskFull               warning   with several pods, one pod's volume
#                                           at that threshold
#   LokiDiskNearlyFull            warning   volume 10 points below that threshold
#   LokiCompactionStale           warning   no successful compaction in twice
#                                           `compactor.compaction_interval`
#                                           plus an hour, at least 3h
#                                           (`metrics.maxCompactionAge`
#                                           overrides)
#   LokiRetentionStale            warning   the same for retention runs and
#                                           `compactor.apply_retention_interval`,
#                                           when `compactor.retention_enabled`
#   LokiChunkFlushFailing         warning   chunks fail to reach the volume
#                                           or the bucket
#   LokiIndexUploadFailing        warning   index tables fail to reach the
#                                           bucket, with a bucket
#   LokiWALCheckpointFailing      warning   write-ahead log checkpoints fail
#   LokiDiscardingLogs            warning   lines dropped at a rate or stream limit
#   LokiRequestErrors             warning   5xx share of a route above
#                                           `metrics.requestErrorRatio`
#   LokiPanics                    warning   a request panicked
#   LokiMemoryNearLimit           warning   resident memory above 90% of
#                                           `resources.limits.memory`, when set
#   LokiRuleEvaluationFailing     warning   the ruler fails to evaluate a
#                                           group's rules, with `rules`
#   LokiRulerNoAlertmanager       warning   the ruler finds no Alertmanager,
#                                           when it sends alerts
#   LokiRulerRemoteWriteBehind    warning   recorded series not sent for
#                                           10 minutes, with recording rules
# With several pods, LokiPodDown, LokiDiskNearlyFull, LokiPodDiskFull,
# LokiMemoryNearLimit, and LokiRulerNoAlertmanager fire per pod and name
# it; a write needs two live ingesters, so one pod's trouble is a warning.
# The disk rules read Loki's own gauge of the volume, which also works on
# hostPath-backed claims where the kubelet reports no volume stats. Loki
# updates that gauge only while `ingester.wal.disk_full_threshold` is above
# 0, so setting it to 0 removes both disk rules. With a bucket, retention
# frees little of the volume, so the disk rules say to grow the claim and
# to check that chunks reach the bucket. Left to the generic rules: crash
# loops and restarts, a write-ahead log replay that keeps the pod unready,
# and a claim filling up where kubelet stats exist. Left to the site: query
# latency, lines dropped for client reasons (too old, out of order, too
# long), senders that stop sending, which their own exporter alerts report,
# and the bucket's own space.
#
# Limits:
#   - One pod without a bucket (`availability.max = "none"` on the
#     StatefulSet). Moving an instance without a bucket to several pods
#     would mean moving the logs on its claim to a bucket; nothing does
#     that.
#   - Three pods, whatever the level above `none`. Every pod runs every
#     component, so more pods do not spread the load of one stream.
#   - No delete API with several pods (above).
#   - One bucket. Moving to another bucket, or from the bucket back to the
#     claim, hides the logs in the old store. There is no setting for it.
#   - Delete requests still within their cancel period
#     (`compactor.delete_request_cancel_period`, 24h by default) when the
#     deploy that wires the bucket starts Loki are never applied: from that
#     start on, the compactor reads delete requests from the bucket only.
#   - Without `rules`, the ruler reads rules from the store Loki applies
#     `common.storage` to: the claim, or with a bucket the bucket. Nothing
#     puts rules there.
#   - Rules come from `rules` only. The ruler's API cannot write rules to
#     its local store.
#   - A tenant ID in `rules` names a ConfigMap and a volume, so it is
#     lowercase letters, digits, and `-`, at most 57 characters.
#   - The build does not parse the LogQL in a rule. A file Loki cannot
#     parse stops the ruler from loading any change to any tenant's rules
#     until it is fixed: the ruler keeps running the rules it had, and its
#     log says "unable to list rules". Seen with Loki 3.7.11 in docker.
#
# Upgrades: upstream asks users to upgrade one release at a time where
# possible and allows skipping releases after a test in a development
# environment. Upgrading from 3.7.8 to 3.7.10 in one deploy, which skips
# 3.7.9, kept the logs and the index, and Grafana's Loki data source stayed
# healthy. Upgrading from 3.7.10 to 3.7.11 kept the logs and the index in
# a kind test, and the pod read them back. Upstream documents no way back.
# In a test, 3.7.8 started on a claim that 3.7.10 had written, reported
# ready, and read its logs. In a test, 3.7.10 did the same with a claim that
# 3.7.11 had written. To go back, deploy the previous package version.
# With a bucket, the build refuses an `image.tag` that names a release
# before 3.7.0: Loki 3.4.6 to 3.6.23 exit at start on
# `compactor.deletion_marker_object_store_prefix`, which the bucket
# settings set. Without a bucket they accept the config.
# The first deploy after the pods gained the label
# `app.kubernetes.io/component: single-binary` restarts them once, one at a
# time, and then changes the Service `<name>` to select by it. The policies
# Kix derives for that Service's callers (`<caller>-to-<name>-ingress` and
# each caller's egress rule) select by the label too, and wait for the
# Service. A Prometheus server's scrape policies select by the
# StatefulSet's selector, so the pods not yet restarted stay scrapeable. On
# kind, with three pods and a pod printing lines throughout, the deploy
# needed no flag and no line was lost; with a Prometheus scraping every 5
# seconds, each pod's `up` dropped only while that pod restarted.

{
  scope,
  lib,
  kix,
  availability,
}:
let
  name = scope.instanceName;
  release = "3.7.11";

  httpPort = 3100;
  dataPath = "/var/loki";
  configDir = "/etc/loki";
  runtimeDir = "/etc/loki-runtime";
  rulesDir = "/etc/loki-rules";

  inherit
    (import ./config.nix {
      inherit
        scope
        lib
        kix
        httpPort
        dataPath
        ;
    })
    bucketOf
    filesystemFrom
    mergeSettings
    ownedFlags
    ;
  tenants = import ./tenants.nix { inherit lib kix; };
  rules = import ./rules.nix { inherit lib kix; };
  ring = import ./ring.nix { inherit lib; };

  # Every pod of this package carries this label, and the Service named
  # after the instance selects by it. loki-microservices names its gateway
  # Service the same, and its pods carry other `app.kubernetes.io/component`
  # values, so during a move between the two packages the old Service never
  # sends a request to a pod of the other. The StatefulSet's selector stays
  # without the label, because Kubernetes cannot change it on an existing
  # StatefulSet. The headless Service does too: Kix applies it before the
  # StatefulSet, so with the label it would list none of the pods that
  # have not yet restarted with it, and the first pod to restart would
  # find no peer through it (`memberlist.join_members`).
  podLabel."app.kubernetes.io/component" = "single-binary";

  # One pod without a bucket: its claim holds every chunk, and a second
  # pod cannot read it. With a bucket, three pods above `none`, so one can
  # be down while the other two take every write.
  replicasOf =
    bucket:
    if bucket == null then
      1
    else
      kix.availability.pick availability {
        none = 1;
        pod = 3;
        node = 3;
        zone = 3;
      };

  # Return the instance's config.yaml and what it is built from, for the
  # build and for alerts.nix, which reads the same settings.
  renderConfig =
    {
      config,
      s3Bucket,
      alertmanager,
      prometheusServer,
      headlessService,
    }:
    let
      bucket = bucketOf config s3Bucket;
      replicas = replicasOf bucket;
      replicated = replicas > 1;
      ringParts = ring.configFor { inherit replicated config; };
      tenantParts = tenants.configFor {
        inherit config;
        runtimeFile = "${runtimeDir}/runtime.yaml";
      };
      ruleParts = rules.configFor {
        onBucket = bucket != null;
        inherit
          config
          dataPath
          rulesDir
          alertmanager
          prometheusServer
          ;
        inherit (tenants) validTenant;
      };
    in
    {
      inherit bucket replicas;
      merged = mergeSettings {
        inherit config bucket;
        ring = ring.ringFor {
          inherit replicated headlessService;
          label = "${scope.namespaceName}/${name}";
        };
        parts = [
          tenantParts
          ruleParts
          ringParts
        ];
      };
      inherit (tenantParts) runtime;
      ruleFiles = ruleParts.files;
      flags = ruleParts.flags ++ ringParts.flags;
    };
in
{
  meta = {
    version = release;
    description = "Grafana Loki single-binary log store backed by a volume or an S3 bucket";
    owner = "platform";
    defaultAliases = [ "loki" ];
    # Upstream's Helm install page for Loki 3.7.11 says "Kubernetes 1.25 or
    # later" and states no newest version, so no maxVersion is set.
    k8s = {
      minVersion = "1.25";
      supported = {
        minVersion = "1.25";
        source = "the prerequisites on the Helm install page for Loki 3.7.11 (docs/sources/setup/install/helm/install-monolithic/_index.md at v3.7.11)";
      };
      reason = "[K0459] loki ${release} requires Kubernetes 1.25 or later. Deploy a Kix release with an older loki package, or move the cluster to a supported Kubernetes version first";
    };
  };

  options = import ./options.nix { inherit lib kix release; };

  deps.s3Bucket.assertions = kix.contracts.experimental.s3Bucket.assertions;

  build = [
    (
      {
        self,
        config,
        scope,
        kix,
        clusterConfig,
        # Required with one replica, refused with several (`dataVolume`).
        # Kix treats a dependency with a default as optional.
        storage ? null,
        storageClasses ? null,
        s3Bucket ? null,
        alertmanager ? null,
        prometheusServer ? null,
        ...
      }:
      let
        rendered = renderConfig {
          inherit
            config
            s3Bucket
            alertmanager
            prometheusServer
            ;
          inherit (self) headlessService;
        };
        inherit (rendered) bucket ruleFiles replicas;
        replicated = replicas > 1;
        onBucket = bucket != null;
        mergedConfig = rendered.merged;
        multiTenantQueries = mergedConfig.querier.multi_tenant_queries_enabled or false;
        hasFilesystemPeriod = builtins.any (p: (p.object_store or null) == "filesystem") (
          mergedConfig.schema_config.configs or [ ]
        );
        credentials = if onBucket then bucket.out.credentials else null;
        guardRuntime = kix.healthCheck.runtimes.python;

        storageClassName =
          if config.storage.storageClassName != null then
            config.storage.storageClassName
          else if storageClasses != null then
            storageClasses.out.storageClassName
          else
            null;
        storageName = "${storage._meta.namespaceName or scope.namespaceName}/${
          storage._meta.instanceName or "?"
        }";

        # One pod mounts the claim of the `storage` dependency. Several pods
        # each get their own claim from `volumeClaimTemplates`, and the
        # bucket holds every chunk and index table any of them can read.
        # Empty when the instance is fine as it is.
        volumeProblem =
          if !replicated then
            lib.optionalAttrs (storage == null) {
              id = "K2838";
              dependency = "storage";
              message = "This instance runs one replica, which keeps its write-ahead log${
                lib.optionalString (!onBucket) ", and all its logs,"
              } on the claim of its storage dependency, but deps.storage is not bound. Kix does not create or switch on a claim for it.";
              fix = "Declare a persistent-volume-claim instance in namespace ${scope.namespaceName} and set deps.storage = ref.${scope.namespaceName}.<that instance> on this instance. If Kix created the claim before, declare it under the name it has (by default the package name, persistent-volume-claim) so it keeps its data.";
            }
          else if storage != null then
            {
              id = "K9368";
              dependency = "storage";
              message = "This instance has deps.s3Bucket and availability \"${availability}\", so it runs ${toString replicas} replicas, each on a claim of its own (storage.size and storage.storageClassName), but deps.storage is bound to ${storageName}. The replicas cannot share that one claim.";
              fix = "If ${storageName} is Loki's old claim, remove it and any deps.storage that names it from the cluster definition, set storage.size for the new claims, and delete Loki's StatefulSet just before the deploy (kubectl delete statefulset ${name} -n ${scope.namespaceName}), because Kubernetes cannot add the new claims to the running pod. If the claim belongs to another workload, set aliases = [ \"<name>Storage\" ] on it and deps.storage = ref.${scope.namespaceName}.<claim> on that workload, so that Kix no longer binds it to Loki. If that claim's instance is named storage, Kix binds it by its name too, and a new name gives the workload a new, empty claim, so copy the data first. If Loki should keep one replica on that claim, set availability = \"none\" on this instance. With kix.modules.experimental.monitoring, name the bucket in monitoring.loki.s3Bucket. That module names Grafana's claim instance storage, so also set monitoring.grafana.persistence.enabled = false, which keeps Grafana's data in an emptyDir that a restart empties, or monitoring.grafana.enabled = false.";
            }
          else if hasFilesystemPeriod then
            {
              id = "K9368";
              option = if bucket.keepsFilesystem then "bucketFrom" else "settings.schema_config.configs";
              message = "This instance has deps.s3Bucket and availability \"${availability}\", so it runs ${toString replicas} replicas, each on a claim of its own, but its schema keeps a period with object_store = \"filesystem\" (${
                if bucket.keepsFilesystem then
                  "the package's period from ${filesystemFrom}, because bucketFrom ${bucket.from} is later"
                else
                  "in settings.schema_config.configs"
              }). Logs under that period are on one claim, which the other pods cannot read.";
              fix = "To keep one replica, set availability = \"none\" on this instance and bind a persistent-volume-claim instance as deps.storage. Once retention has deleted every log stored before ${bucket.from}, set bucketFrom to ${filesystemFrom} or earlier, which drops the filesystem period, and remove filesystem periods from settings.schema_config.configs.";
            }
          else
            { };

        claimTemplate = {
          metadata.name = "data";
          spec = {
            accessModes = [ "ReadWriteOnce" ];
            resources.requests.storage = toString config.storage.size;
          }
          // lib.optionalAttrs (storageClassName != null) { inherit storageClassName; };
        };
        # The claim template's volume, which the StatefulSet declares.
        claimMount = {
          name = "data";
          mountPath = dataPath;
        };
        guardPy = builtins.readFile ./bucket-guard.py;

        # A bucket outside the cluster gets egress to the world on its port.
        # A bucket inside it gets the policy Kix derives from the edge its
        # `out.url` carries, such as garage-bucket's. A URL inside the
        # cluster with no edge would get no egress at all, so it is refused.
        storeWorldPort =
          let
            url = bucket.out.url;
            # The s3Bucket contract parses the URL with the same function.
            parsed = kix.endpoints.parseUrl url;
          in
          if !onBucket then
            null
          else if !kix.endpoints.isClusterHost clusterConfig.clusterDomain parsed.host then
            parsed.port
          # Without egress enforcement, or with an edge Kix derives the
          # policy from, nothing more is needed.
          else if builtins.hasContext url || !kix.endpoints.egressEnforced scope then
            null
          else
            scope.fail {
              id = "K0607";
              dependency = "s3Bucket";
              message = "deps.s3Bucket has url \"${url}\", a host inside the cluster that no Kix instance provides. This cluster blocks outgoing traffic that no network policy allows, and Kix cannot write a policy for a host it does not run.";
              fix = "Connect deps.s3Bucket to an in-cluster bucket instance managed by Kix (such as garage-bucket), or point kix.mkImport's out.url at an S3 endpoint outside the cluster.";
            };

        # Loki parses flags with Go's flag package (pkg/util/cfg/flag.go
        # upstream).
        args = kix.mergeArgs {
          inherit scope;
          parser = "go";
          args = [
            {
              names = [ "-target" ];
              reason = "this package runs Loki in single-binary mode inside one pod.";
            }
            {
              flags = [ "-config.file=${configDir}/config.yaml" ];
              from = "the settings option, which builds config.yaml";
              fix = "Remove it from extraArgs and configure Loki in settings instead.";
            }
            {
              flags = [ "-config.expand-env=true" ];
              reason = "Loki must expand environment variables referenced in settings.";
            }
          ]
          ++ ownedFlags {
            inherit onBucket;
            overridesOn = config.tenants.overrides != { };
          }
          ++ rendered.flags;
        } config.extraArgs;
      in
      {
        configMap = scope.mkResource {
          apiVersion = "v1";
          kind = "ConfigMap";
          name = "${name}-config";
          data."config.yaml" = builtins.toJSON mergedConfig;
        };

        dataMount =
          if replicated || storage == null then
            null
          else
            kix.mount.pvc storage {
              name = "data";
              mountPath = dataPath;
            };
        configMount = kix.mount.configMap self.configMap {
          name = "config";
          mountPath = configDir;
          readOnly = true;
        };
        # Loki rereads this file every `runtime_config.period` (10s), and the
        # kubelet updates a mounted ConfigMap in place, so a change to the
        # overrides needs no restart and the pod template carries no
        # checksum of it.
        runtimeConfigMap =
          if rendered.runtime == null then
            null
          else
            scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "${name}-runtime";
              data."runtime.yaml" = builtins.toJSON rendered.runtime;
            };
        runtimeMount =
          if rendered.runtime == null then
            null
          else
            kix.mount.configMap self.runtimeConfigMap {
              name = "runtime";
              mountPath = runtimeDir;
              readOnly = true;
            };

        # One ConfigMap of rule files per tenant, mounted as that tenant's
        # directory. The ruler rereads them every `ruler.poll_interval`, so
        # they carry no checksum either. The keys carry a prefix, because
        # the library drops a part named `root` or `meta`.
        rulesConfigMaps = lib.mapAttrs' (
          tenant: files:
          lib.nameValuePair "rules-${tenant}" (
            scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "${name}-rules-${tenant}";
              data = files;
            }
          )
        ) ruleFiles;
        rulesMounts = lib.mapAttrsToList (
          tenant: _:
          kix.mount.configMap self.rulesConfigMaps."rules-${tenant}" {
            name = "rules-${tenant}";
            mountPath = "${rulesDir}/${tenant}";
            readOnly = true;
          }
        ) ruleFiles;

        tmpMount = kix.mount.emptyDir {
          name = "tmp";
          mountPath = "/tmp";
          sizeLimit = "256Mi";
        };

        guardScript =
          if onBucket then
            scope.mkResource {
              apiVersion = "v1";
              kind = "ConfigMap";
              name = "${name}-bucket-guard";
              data."bucket-guard.py" = guardPy;
            }
          else
            null;
        guardScriptMount =
          if onBucket then
            kix.mount.configMap self.guardScript {
              name = "bucket-guard";
              mountPath = "/bucket-guard";
              readOnly = true;
            }
          else
            null;

        storeEgress =
          if storeWorldPort == null then
            null
          else
            kix.operandPolicy {
              inherit scope;
              name = "${name}-object-storage";
              operandOf = null;
              selector = scope.selectorLabels;
              egress =
                (scope.networkPolicyEnforcer.netpol.translateIntentRules {
                  intents.store.egress = [
                    {
                      to = "world";
                      ports = [
                        {
                          port = storeWorldPort;
                          protocol = "TCP";
                        }
                      ];
                    }
                  ];
                }).egressRules;
            };

        serviceAccount = scope.mkResource {
          apiVersion = "v1";
          kind = "ServiceAccount";
          inherit name;
          extra.automountServiceAccountToken = false;
        };

        statefulSet =
          if volumeProblem != { } then
            scope.fail volumeProblem
          else
            {
              inherit name;
              labels."app.kubernetes.io/name" = "loki";
              # Loki cannot start without reaching its bucket.
              requires = lib.optional (self.storeEgress != null) self.storeEgress;
              spec = {
                headlessService = self.headlessService;
                inherit replicas;
                # A pod needs nothing from the others to start: it finds them
                # through the headless Service, which lists pods before they
                # are ready. Starting them together forms the ring at once,
                # where one at a time would take three startups.
                ${if replicated then "podManagementPolicy" else null} = "Parallel";
                selector.matchLabels = scope.selectorLabels;
                template = {
                  metadata.labels = podLabel;
                  metadata.annotations = {
                    "checksum/config" = self.configMap.out.contentHash;
                  }
                  // lib.optionalAttrs onBucket {
                    "checksum/bucket-guard" = self.guardScript.out.contentHash;
                  }
                  // lib.optionalAttrs (credentials != null && credentials.out ? contentHash) {
                    "checksum/s3-credentials" = credentials.out.contentHash;
                  };
                  spec = {
                    serviceAccount = self.serviceAccount;
                    automountServiceAccountToken = false;
                    # Without a bucket, enough to close the write-ahead log; the
                    # next start replays it. With one, Loki also flushes every
                    # in-memory chunk to the bucket as it stops
                    # (`ingester.wal.flush_on_shutdown`). 120 seconds leaves the
                    # stop and the next pod's start inside the 180 seconds a
                    # deploy waits for the workload.
                    terminationGracePeriodSeconds = if onBucket then 120 else 30;
                    securityContext = {
                      runAsNonRoot = true;
                      runAsUser = 10001;
                      runAsGroup = 10001;
                      fsGroup = 10001;
                      fsGroupChangePolicy = "OnRootMismatch";
                      seccompProfile.type = "RuntimeDefault";
                    };
                    ${if onBucket then "initContainers" else null} = lib.singleton {
                      name = "bucket-guard";
                      image = kix.image.ref config.bucketGuard.image;
                      imagePullPolicy = config.bucketGuard.image.pullPolicy;
                      command = guardRuntime.interpreter ++ [
                        "-I"
                        "/bucket-guard/bucket-guard.py"
                      ];
                      env = kix.mkEnvVars (
                        guardRuntime.env
                        // {
                          BUCKET_FROM = bucket.from;
                          DATA_DIR = dataPath;
                          MARKER_FILE = "${dataPath}/bucket-from";
                          TENANTS_ENABLED = lib.boolToString config.tenants.enabled;
                          TENANTS_FILE = "${dataPath}/tenants-enabled";
                        }
                        // lib.optionalAttrs (!hasFilesystemPeriod) { NO_FILESYSTEM_PERIOD = "1"; }
                      );
                      resources = {
                        requests = {
                          cpu = "10m";
                          memory = "32Mi";
                        };
                        limits = {
                          cpu = "100m";
                          memory = "64Mi";
                        };
                      };
                      securityContext = {
                        allowPrivilegeEscalation = false;
                        readOnlyRootFilesystem = true;
                        capabilities.drop = [ "ALL" ];
                      };
                      ${if replicated then "volumeMounts" else null} = [ claimMount ];
                    };
                    containers = [
                      {
                        name = "loki";
                        image = kix.image.ref config.image;
                        imagePullPolicy = config.image.pullPolicy;
                        inherit args;
                        env = kix.mkEnvVars (
                          kix.mergeEnv {
                            inherit scope;
                            owned =
                              lib.optional replicated {
                                vars.POD_IP.valueFrom.fieldRef.fieldPath = "status.podIP";
                                from = "the pod's IP, which Loki registers in its rings (common.instance_addr)";
                              }
                              ++ lib.optionals onBucket [
                                {
                                  vars = {
                                    AWS_ACCESS_KEY_ID = credentials.out.keyRef "accessKeyId";
                                    AWS_SECRET_ACCESS_KEY = credentials.out.keyRef "secretAccessKey";
                                  };
                                  # Loki's S3 client sends a session token from the
                                  # environment with the key above, and the store
                                  # then refuses the key.
                                  names = [ "AWS_SESSION_TOKEN" ];
                                  from = "the Secret provided by deps.s3Bucket";
                                }
                                {
                                  names = [
                                    "AWS_PROFILE"
                                    "AWS_CONFIG_FILE"
                                    "AWS_SHARED_CREDENTIALS_FILE"
                                  ];
                                  reason = "Loki must use the S3 credentials from deps.s3Bucket rather than external AWS profile or credential files.";
                                }
                              ];
                          } config.env
                        );
                        # gRPC (9095) is not on the Services: with one pod it
                        # stays inside the pod, and with several the pods dial
                        # each other by pod IP through the ring.
                        ports = [ (kix.port "http" httpPort) ];
                        readinessProbe = {
                          httpGet = {
                            path = "/ready";
                            port = "http";
                          };
                          initialDelaySeconds = 15;
                          periodSeconds = 10;
                        };
                        # /ready answers 503 while the write-ahead log replays
                        # after a restart, which can take minutes, so liveness
                        # only asks whether the port is open.
                        livenessProbe = {
                          tcpSocket.port = "http";
                          periodSeconds = 20;
                          failureThreshold = 6;
                        };
                        inherit (config) resources;
                        securityContext = {
                          allowPrivilegeEscalation = false;
                          readOnlyRootFilesystem = true;
                          capabilities.drop = [ "ALL" ];
                        };
                        ${if replicated then "volumeMounts" else null} = [ claimMount ];
                      }
                    ];
                  };
                };
                ${if replicated then "volumeClaimTemplates" else null} = [ claimTemplate ];
              };
            }
            // lib.optionalAttrs (!onBucket) {
              availability = {
                max = "none";
                reason = "Without deps.s3Bucket, Loki keeps its chunks and index on one ReadWriteOnce claim (the storage dependency), which a second pod cannot read. Connect deps.s3Bucket to run several replicas.";
              };
            }
            |> kix.withMountsOn "loki" (
              lib.optional (self.dataMount != null) self.dataMount
              ++ [
                self.configMount
                self.tmpMount
              ]
              ++ lib.optional (self.runtimeMount != null) self.runtimeMount
              ++ self.rulesMounts
            )
            |> (
              if onBucket then
                kix.withMountsOn "bucket-guard" (
                  lib.optional (self.dataMount != null) self.dataMount ++ [ self.guardScriptMount ]
                )
              else
                lib.id
            )
            |> scope.mkStatefulSet;

        # Governs the StatefulSet's pod DNS. With one replica nothing dials
        # it. With several, the pods find each other through its name
        # (`memberlist.join_members`), so config.yaml reads its `out.fqdn`.
        # The ConfigMap is in the StatefulSet's pod template, so this
        # Service then selects through `rawSelector`, since `out.selector`
        # would recurse, and it publishes pods before they are ready, so a
        # starting pod finds its peers. The component label keeps its labels
        # distinct from the client Service's.
        headlessService =
          if replicated then
            scope.mkResource {
              apiVersion = "v1";
              kind = "Service";
              name = "${name}-headless";
              labels."app.kubernetes.io/component" = "headless";
              spec = {
                clusterIP = "None";
                publishNotReadyAddresses = true;
                selector = self.statefulSet.rawSelector;
                ports = [
                  {
                    name = "http";
                    port = httpPort;
                    protocol = "TCP";
                  }
                ];
              };
            }
          else
            self.statefulSet
            |> kix.service.fromWorkload {
              name = "${name}-headless";
              labels."app.kubernetes.io/component" = "headless";
              spec.clusterIP = "None";
            }
            |> scope.mkResource;

        service =
          self.statefulSet
          |> kix.service.fromWorkload {
            inherit name;
            labels."app.kubernetes.io/component" = "server";
            spec.selector = podLabel;
          }
          |> scope.mkResource;

        root = {
          resource = self.service;
          out = kix.contracts.loki.check scope {
            serviceUrl = self.service.out.url { };
            # The one process serves pushes on the same port.
            pushUrl = self.service.out.url { };
            version = kix.image.version config.image;
            tenants = {
              inherit (config.tenants) enabled;
              multiTenantQueries =
                if builtins.isBool multiTenantQueries then
                  multiTenantQueries
                else
                  scope.fail {
                    option = "settings.querier.multi_tenant_queries_enabled";
                    message = "settings.querier.multi_tenant_queries_enabled must be a boolean (true or false), got ${builtins.toJSON multiTenantQueries}.";
                    fix = "Set settings.querier.multi_tenant_queries_enabled to true or false, or remove it to keep the default (false).";
                  };
            };
          };
        };
      }
    )

    (import ./alerts.nix {
      inherit
        kix
        name
        renderConfig
        ;
    })

    (kix.healthCheck {
      env =
        {
          self,
          config,
          deps,
        }:
        let
          replicas = replicasOf (bucketOf config (deps.s3Bucket or null));
        in
        {
          LOKI_URL = self.root.out.serviceUrl;
        }
        # Any tenant answers the probe's queries.
        // lib.optionalAttrs config.tenants.enabled {
          LOKI_TENANT = "health-check";
        }
        # With several replicas the probe asks every pod, through the
        # headless Service's addresses, how many ingesters its ring holds:
        # a pod alone in its ring answers /ready but refuses every push.
        // lib.optionalAttrs (replicas > 1) {
          LOKI_PODS_URL = "http://${self.headlessService.out.fqdn}:${toString httpPort}";
          LOKI_REPLICAS = toString replicas;
        };
      script = builtins.readFile ./health-check.py;
    })
  ];
}
