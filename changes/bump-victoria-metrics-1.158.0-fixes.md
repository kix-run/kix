+++
kind = "fixed"
packages = ["victoria-metrics-agent", "victoria-metrics-alert", "victoria-metrics-cluster"]
+++
VictoriaMetrics 1.158.0 fixes regular expressions that put `\b`, `\B`, or `^` after a literal prefix in relabeling rules and series filters. For example, `foo\b.*` matched `foobar` and missed `foo bar`, so a relabeling rule with such an expression may now keep or drop series it did not before. vmagent no longer leaks memory when a scrape target's series change between scrapes. vmalert uses less memory for recording rules over many series, and no longer loses the results of rules it evaluates while it shuts down. A query could miss series registered moments before, and now finds them.
