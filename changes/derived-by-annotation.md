+++
kind = "note"
library = ["scope.mkResource", "scope.mkClusterResource"]
state = true
id = "K9375"
+++
Network policies that Kix derives now carry the annotation `kix.run/derived-by`, which names the hook that built them, such as `netpol`. The first deploy after the upgrade updates each derived policy once to add the annotation. No other object changes, and no pods restart. Validation check 12 now skips a network policy only when its manifest carries this annotation. The scope builders reject the annotation with `[K9375]`, so a package cannot mark its own policies as derived.
