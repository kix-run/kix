+++
kind = "fixed"
+++
The Secret and ConfigMap key checks now read `kix.run/cede-fields` as the CLI does, keeping a list selector such as `[name="a",data=1]` in one piece. Before, a selector field named `data`, `binaryData`, or `stringData` made Kix treat the object as ceding its data and skip the key checks for it.
