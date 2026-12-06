+++
kind = "note"
state = true
+++
Objects that Kix's hooks build, the network policies and PodDisruptionBudgets that Kix derives, now carry the annotation `kix.run/derived-by`. It names the hook that built them, such as `netpol` or `availability`. The first deploy after the upgrade updates each of these objects once to add the annotation. No other object changes, and no pods restart. Validation check 12 now skips a network policy only when its manifest carries this annotation.
