+++
kind = "note"
packages = ["grafana"]
+++
The first deploy of `grafana` 13.3.2 restarts the Grafana pod once. Grafana 13.3.2 ran no database migrations on a database that 13.3.1 had written, so the data stays as it is and you do not need to act. In our test, Grafana 13.3.1 started again on that database and served it.
