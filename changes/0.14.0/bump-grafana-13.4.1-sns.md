+++
kind = "fixed"
packages = ["grafana"]
+++
With Grafana 13.4.1, which `grafana` now deploys, an Amazon SNS contact point with its own API URL no longer sends requests to AWS STS for web identity or AWS profile credentials to that URL. Grafana sends them to the AWS STS endpoint.
