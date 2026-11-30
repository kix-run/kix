+++
kind = "note"
packages = ["experimental/reloader"]
+++
`reloader` runs reloader 1.4.25 instead of 1.4.24. The first deploy after you upgrade restarts the reloader pods once, and the new leader takes the Lease about 15 to 20 seconds later. To go back, deploy the previous Kix version: reloader 1.4.24 takes the Lease from 1.4.25 and restarts a workload when its Secret changes.
