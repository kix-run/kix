# The peers of an egress rule with `to = "internet"`: every public address, and
# nothing in the cluster, in a private network, or on the node itself. Both
# enforcers build the rule from this list, so it means the same on each.

{ lib }:

let
  exceptIpv4 = [
    "0.0.0.0/8"
    "10.0.0.0/8"
    # Shared address space. Some clouds use it for pods, and Alibaba Cloud's
    # metadata server is in it.
    "100.64.0.0/10"
    "127.0.0.0/8"
    # Azure's platform server, which gives a node its credentials. Its address
    # is in a public range but answers only inside Azure.
    "168.63.129.16/32"
    # Link-local, with the metadata servers of most clouds.
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.0.0.0/24"
    "192.168.0.0/16"
    "198.18.0.0/15"
    # Multicast, reserved, and broadcast.
    "224.0.0.0/3"
  ];

  # Every public IPv6 address is in 2000::/3. These two ranges in it hold an
  # IPv4 address, which could be a private one (Teredo and 6to4).
  publicIpv6 = "2000::/3";
  exceptIpv6 = [
    "2001::/32"
    "2002::/16"
  ];

  isIpv6 = lib.hasInfix ":";
  # Return whether an IPv6 range is inside 2000::/3. Kubernetes refuses an
  # exception outside the range it narrows.
  isPublicIpv6 = cidr: builtins.match "[23][0-9a-fA-F]{3}:.*" cidr != null;
in
{
  # Return the public ranges as `{ cidr; except; }`, without the ranges in
  # `clusterRanges`. A cluster can use public addresses for its nodes or pods.
  publicRanges = clusterRanges: [
    {
      cidr = "0.0.0.0/0";
      except = lib.unique (exceptIpv4 ++ builtins.filter (c: !(isIpv6 c)) clusterRanges);
    }
    {
      cidr = publicIpv6;
      except = lib.unique (exceptIpv6 ++ builtins.filter isPublicIpv6 clusterRanges);
    }
  ];
}
