"""The chart surface that each known values-map intent needs."""

_PODS = ("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "ReplicaSet", "Pod")
_RBAC = ("Role", "RoleBinding", "ClusterRole", "ClusterRoleBinding")

# An intent needs a matching resource, an exact path suffix and a compatible default.
# Value: (resource kinds, values-key suffixes, value type "bool" | "str" | "map").
INTENT_SURFACES: dict[str, tuple[tuple[str, ...], tuple[str, ...], str]] = {
    "ingress.enable": (("Ingress",), ("ingress.enabled",), "bool"),
    "ingress.className": (("Ingress",), ("ingress.className", "ingress.ingressClassName"), "str"),
    "networkPolicy.enable": (("NetworkPolicy",), ("networkPolicy.enabled",), "bool"),
    "rbac.create": (_RBAC, ("rbac.create",), "bool"),
    "pdb.enable": (
        ("PodDisruptionBudget",),
        ("pdb.enabled", "podDisruptionBudget.enabled"),
        "bool",
    ),
    "securityContext.pod": (_PODS, ("podSecurityContext",), "map"),
    "securityContext.container": (_PODS, ("securityContext", "containerSecurityContext"), "map"),
    "scheduling.nodeSelector": (_PODS, ("nodeSelector",), "map"),
    "probes.readiness": (_PODS, ("readinessProbe",), "map"),
}
