# The Kafka versions Strimzi 1.4.0 runs (kafka-versions.yaml upstream), with
# each version's newest metadata version and the digest of its image
# (`crane digest quay.io/strimzi/kafka:1.4.0-kafka-<version>`).
{
  "4.3.0" = {
    metadataVersion = "4.3-IV0";
    digest = "sha256:574917236cc55e47962777d3a1914b968e05601810f79b48f40ecfe2eac923a8";
  };
  "4.3.1" = {
    metadataVersion = "4.3-IV0";
    digest = "sha256:93441c9f6fd03e989490b19f3b2e1857d2155f442e89939df961a9f0dad55490";
  };
  "4.3.2" = {
    metadataVersion = "4.3-IV0";
    digest = "sha256:a6510260e8b84b20c240a6bf5c3f0c16649b1234623aa7b7b7d14a1e0b3f97c3";
  };
  "4.4.0" = {
    metadataVersion = "4.4-IV2";
    digest = "sha256:701c73e93a5f3b0036b1007332eaa7a333aa164be9e623297062f9b3fda010a0";
  };
}
