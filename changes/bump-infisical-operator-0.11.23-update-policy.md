+++
kind = "silent"
packages = ["experimental/infisical-operator"]
+++
With Infisical operator 0.11.23, an InfisicalPushSecret with `updatePolicy: None` no longer pushes changes from its source Secret to keys that already exist in Infisical. Operator 0.11.22 did push them for keys the InfisicalPushSecret had created. Before you upgrade, check each InfisicalPushSecret that sets `updatePolicy: None`. If changes to its source Secret must keep reaching Infisical, remove `updatePolicy` to keep overwriting only the keys it created, or set `updatePolicy: Replace` to also overwrite keys created by others. Both settings also replace generated passwords when the operator restarts or resyncs, so move each generator to its own InfisicalPushSecret with `updatePolicy: None`. If you go back to 0.11.22, the operator overwrites the kept keys when it starts, including generated passwords. Before you go back, save any generated password you still need.
