# 2027-01-01 · `kix/packages/stable/cnpg-cluster` · The package sets no `max_slot_wal_keep_size`, because CloudNativePG 1.31.0 does not replace a slot that passed the limit.

Without the limit, the slot of a standby that is away keeps WAL until the primary's volume is full, and PostgreSQL stops. CloudNativePG's documentation advises to set it.

With the limit, PostgreSQL marks the slot as lost (`wal_status = 'lost'`). PostgreSQL 18 then refuses each connection that uses the slot. The operator only checks that a slot of that name exists, so it leaves the lost one in place. The standby follows from the WAL archive, does not stream, and does not count as a synchronous standby, while the Cluster reports as healthy. This is CloudNativePG issue 11646.

The PostgreSQL part was confirmed on 2027-01-01 with two local 18.7 servers: after the slot was lost, the standby caught up from the archive and its streaming was refused. It streamed again within 8 seconds after the slot was dropped and created again. The operator part was read in its source and not tried.

When an operator release replaces lost slots, set the limit by default, for example to a quarter of the volume, and make the thresholds of `CNPGReplicationSlotInactive` and `CNPGReplicationSlotFillingVolume` follow it. Until then those two alerts are the protection.
