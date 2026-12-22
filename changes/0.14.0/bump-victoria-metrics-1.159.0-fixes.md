+++
kind = "fixed"
packages = ["victoria-metrics-agent", "victoria-metrics-cluster"]
+++
VictoriaMetrics 1.159.0 fixes a rare case where vmstorage stopped accepting samples under a high ingestion rate. vmstorage also no longer changes large integer samples when it merges them with a block that holds only staleness markers: a stored `6669038595` could read back as `6669038595.000001`. Samples that already changed keep the wrong value. A crafted regular expression in a relabeling rule or series filter can no longer crash the process. vmselect no longer leaks memory on `count_values(...) without (...)`, `label_graphite_group` returns groups in the order you list them, and `label_map`, `label_uppercase`, and `label_lowercase` no longer add a label that the series does not have. vmagent now reads a sample that has an OpenMetrics exemplar but no labels correctly, and limits the scrape timeout to the scrape interval when service discovery or relabeling sets a longer timeout.
