# The Karpenter controller's Kubernetes permissions. Upstream publishes them
# only as Helm templates, so they are written here: `core` and `aws` from
# clusterrole-core.yaml and clusterrole.yaml, `leaderElection` and `dns`
# from role.yaml, and `admin` from aggregate-clusterrole.yaml, all in
# charts/karpenter/templates.
#
# The NodeRepair feature gate needs `patch` on nodes/status, which the
# template adds only with the gate on. It is always granted here, because the
# controller may already patch and delete every node.
#
# The PodDeletionCostManagement feature gate also needs `patch` on pods,
# which the template adds only with the gate on. It is left out here.
{ rbac }:

let
  inherit (rbac)
    allow
    emit
    grant
    group
    watch
    ;
  refs = apiGroup: names: map (r: (group apiGroup names).${r}) names;
  read = apiGroup: names: watch (refs apiGroup names);
  write =
    verbs: apiGroup: names:
    allow verbs (refs apiGroup names);
in
{
  core = grant [
    (read "karpenter.sh" [
      "nodepools"
      "nodepools/status"
      "nodeclaims"
      "nodeclaims/status"
      "nodeoverlays"
      "nodeoverlays/status"
    ])
    (read "autoscaling.x-k8s.io" [
      "capacitybuffers"
      "capacitybuffers/status"
    ])
    (read "" [
      "podtemplates"
      "pods"
      "nodes"
      "persistentvolumes"
      "persistentvolumeclaims"
      "replicationcontrollers"
      "namespaces"
      "events"
    ])
    (read "storage.k8s.io" [
      "storageclasses"
      "csinodes"
      "volumeattachments"
    ])
    (read "apps" [
      "daemonsets"
      "deployments"
      "replicasets"
      "statefulsets"
    ])
    (read "batch" [ "jobs" ])
    (read "autoscaling.k8s.io" [ "verticalpodautoscalers" ])
    # Shows whether the VerticalPodAutoscaler definition is installed.
    (allow [ "get" ] (
      rbac.restrictTo [
        "verticalpodautoscalers.autoscaling.k8s.io"
      ] (group "apiextensions.k8s.io" [ "customresourcedefinitions" ]).customresourcedefinitions
    ))
    (read "policy" [ "poddisruptionbudgets" ])
    (read "resource.k8s.io" [
      "deviceclasses"
      "resourceclaims"
      "resourceclaimtemplates"
      "resourceslices"
    ])
    (write [ "create" "delete" "update" "patch" ] "karpenter.sh" [
      "nodeclaims"
      "nodeclaims/status"
    ])
    (write [ "update" "patch" ] "karpenter.sh" [
      "nodepools"
      "nodepools/status"
      "nodeoverlays/status"
    ])
    (write [ "update" "patch" ] "autoscaling.x-k8s.io" [ "capacitybuffers/status" ])
    (emit (group "" [ "events" ]).events)
    (write [ "patch" "delete" "update" ] "" [ "nodes" ])
    (write [ "create" ] "" [ "pods/eviction" ])
    (write [ "delete" ] "" [ "pods" ])
  ];

  aws = grant [
    (read "karpenter.k8s.aws" [ "ec2nodeclasses" ])
    (write [ "patch" "update" ] "karpenter.k8s.aws" [
      "ec2nodeclasses"
      "ec2nodeclasses/status"
    ])
    (write [ "patch" ] "" [ "nodes/status" ])
  ];

  # Kubernetes cannot limit `create` to one name.
  leaderElection =
    leaseName:
    let
      leases = (group "coordination.k8s.io" [ "leases" ]).leases;
    in
    grant [
      (allow [ "get" "watch" ] leases)
      (allow [ "patch" "update" ] (rbac.restrictTo [ leaseName ] leases))
      (allow [ "create" ] leases)
    ];

  dns = grant [
    (allow [ "get" ] (rbac.restrictTo [ "kube-dns" ] (group "" [ "services" ]).services))
  ];

  admin =
    let
      verbs = [
        "get"
        "list"
        "watch"
        "create"
        "delete"
        "patch"
      ];
    in
    grant [
      (write verbs "karpenter.sh" [
        "nodepools"
        "nodepools/status"
        "nodeclaims"
        "nodeclaims/status"
      ])
      (write verbs "karpenter.k8s.aws" [ "ec2nodeclasses" ])
    ];
}
