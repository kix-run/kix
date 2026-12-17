+++
kind = "error"
cli = ["--sarif"]
id = "K0719"
remove-in = "0.11"
removed = true
+++
`kix check --sarif` is now `kix check -o sarif`. The SARIF document is the same. `kix check --sarif` fails with an error that names the new form.
