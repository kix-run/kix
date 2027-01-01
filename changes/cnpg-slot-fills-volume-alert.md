+++
kind = "added"
packages = ["cnpg-cluster"]
+++
The new critical alert `CNPGReplicationSlotFillingVolume` fires when an inactive replication slot holds back so much WAL that half of the room for it on the primary's volume is gone. PostgreSQL stops when that volume is full. Before, the first critical alert was `KubePersistentVolumeFillingUp` at 3% free space. `CNPGReplicationSlotInactive` still warns at a quarter of the volume.
