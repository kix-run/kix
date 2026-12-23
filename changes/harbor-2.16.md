+++
kind = "note"
packages = ["harbor"]
+++
`harbor` now runs Harbor 2.16.0 instead of 2.15.5. The first deploy after you upgrade restarts every Harbor pod, and core migrates the database to schema 190. Images pushed before the upgrade still pull. Harbor 2.15.5 does not start on a migrated database, so `kix rollback` alone cannot take you back. To go back, stop core and jobservice, archive the database's last WAL, delete the database Cluster, and deploy the older images with `cnpg-cluster`'s `restore` set to a time before the upgrade. The steps are in the package's header. If you might need to go back, check that the database's backups work before you upgrade. Harbor 2.16.0 adds custom project roles. Webhooks to private addresses work as they did in 2.15.5.
