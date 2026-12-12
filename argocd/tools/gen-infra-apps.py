#!/usr/bin/env python3
"""Generate argocd/apps/infra-*.yaml (Phase 2: infra/ under Argo CD).
Usage: python3 argocd/tools/gen-infra-apps.py . main "$(python3 argocd/tools/gen-infra-apps.py --auto)"
       --auto prints the default auto-sync list (every app except the AUTO_EXCLUDE ones).
Edit the APPS table below, regenerate, commit the YAML."""
import sys, yaml, os
# Apps to leave on manual sync. infra-ceph-csi-operator: until the cutover in
# infra/ceph-csi/OPERATOR-MIGRATION.md (phase 2) is done.
AUTO_EXCLUDE = {"infra-ceph-csi-operator"}
AUTO_LIST = "--auto" in sys.argv
if not AUTO_LIST:
    root, rev, auto = sys.argv[1], sys.argv[2], set(filter(None, sys.argv[3].split(",")))
REPO = "https://github.com/emcniece/homelab.git"

# name: (namespace, wave, sources, extra)
# source kinds: ("dir", path, include, exclude, recurse) | ("kustomize", path) | ("helm", repoURL, chart, version, release, [valueFiles])
APPS = {
  # cert-manager is not here: its install is hand-patched and upgraded with
  # infra/cert-manager/build.sh, whose output (cert-manager-core.yaml) is gitignored.
  "infra-metallb": ("metallb-system", -2, [("dir", "infra/metallb", None, None, False)], {}),
  "infra-kube-vip": ("kube-system", -2, [("dir", "infra/kube-vip", None, None, False)], {}),
  "infra-coredns": ("kube-system", -2, [("dir", "infra/coredns", None, None, False)], {}),
  "infra-cnpg-config": ("cnpg-system", -2, [("dir", "infra/cnpg", None, None, False)], {}),
  "infra-device-plugins": ("kube-system", -2, [
      ("dir", "infra/amd-gpu-device-plugin", None, None, False),
      ("dir", "infra/generic-device-plugin", None, None, False)], {}),
  "infra-descheduler": ("kube-system", 0, [
      ("helm", "https://kubernetes-sigs.github.io/descheduler/", "descheduler", "0.37.0", "descheduler", ["infra/descheduler/values.yaml"])], {}),
  "infra-traefik": ("traefik-system", -1, [
      ("helm", "https://traefik.github.io/charts", "traefik", "37.1.2", "traefik", ["infra/traefik/traefik-values.yaml"]),
      ("dir", "infra/traefik", None, "{cert-manager.yaml,traefik-values.yaml,traefik-values-clean.yaml}", False)],
      {"ssa": True}),
  "infra-openbao": ("openbao", -1, [
      ("helm", "https://openbao.github.io/openbao-helm", "openbao", "0.30.8", "openbao", ["infra/openbao/values.yaml"]),
      ("dir", "infra/openbao", None, "values.yaml", False)], {}),
  "infra-external-secrets": ("external-secrets", -1, [
      ("helm", "https://charts.external-secrets.io", "external-secrets", "2.15.0", "external-secrets", ["infra/external-secrets/values.yaml"]),
      ("dir", "infra/external-secrets", None, "values.yaml", True)], {"ssa": True}),
  "infra-ceph-csi-rbd": ("ceph-csi-rbd", -1, [
      ("helm", "https://ceph.github.io/csi-charts", "ceph-csi-rbd", "3.18.2", "ceph-csi-rbd", ["infra/ceph-csi/ceph-rbd-values.yaml"])], {}),
  "infra-ceph-csi-cephfs": ("ceph-csi-cephfs", -1, [
      ("helm", "https://ceph.github.io/csi-charts", "ceph-csi-cephfs", "3.18.2", "ceph-csi-cephfs", ["infra/ceph-csi/ceph-cephfs-values.yaml"])], {}),
  "infra-ceph-csi": ("ceph-csi-operator-system", -1, [
      ("dir", "infra/ceph-csi", "externalsecrets.yaml", None, False)], {}),
  # Ceph-CSI Operator v1.1.0 (replaces the Helm charts above after the cutover).
  "infra-ceph-csi-operator": ("ceph-csi-operator-system", -1, [
      ("dir", "infra/ceph-csi-operator", None, None, False)], {"ssa": True}),
  "infra-proxmox-csi": ("csi-proxmox", -1, [("kustomize", "infra/k8s-proxmox-csi")], {}),
  "infra-tailscale": ("tailscale", 0, [("kustomize", "infra/tailscale")], {}),
  "infra-monitoring": ("monitoring", 0, [("kustomize", "infra/monitoring")], {}),
  "infra-monitoring-ceph-mgr": ("monitoring", 0, [("kustomize", "infra/monitoring/ceph-mgr")], {}),
  # Deploys new app images (writes digests into Applications); see
  # infra/argocd-image-updater/. Same chart repo as Argo CD itself.
  "infra-argocd-image-updater": ("argocd", 0, [
      ("helm", "https://argoproj.github.io/argo-helm", "argocd-image-updater", "1.5.1", "argocd-image-updater",
       ["infra/argocd-image-updater/values.yaml"]),
      ("dir", "infra/argocd-image-updater", None, "values.yaml", False)], {"ssa": True}),
  "infra-arc": ("arc-systems", 0, [
      ("helm", "ghcr.io/actions/actions-runner-controller-charts", "gha-runner-scale-set-controller", "0.14.2", "arc",
       ["infra/actions-runner-controller/controller-values.yaml"]),
      ("dir", "infra/actions-runner-controller", None, "{controller-values.yaml,runner-values*.yaml}", False)], {"ssa": True}),
}
RUNNERS = {  # release: values files (in order)
  "belay-runners": ["runner-values-belay.yaml"],
  "glyphdex-runners": ["runner-values.yaml"],
  "moneymaker-runners": ["runner-values-moneymaker.yaml"],
  "trailwave-runners": ["runner-values-trailwave.yaml"],
  "trailwave-runners-e2e": ["runner-values-trailwave.yaml", "runner-values-trailwave-e2e.yaml"],
}
for rel, vf in RUNNERS.items():
    APPS["arc-" + rel] = ("arc-runners", 1, [
        ("helm", "ghcr.io/actions/actions-runner-controller-charts", "gha-runner-scale-set", "0.14.2", rel,
         ["infra/actions-runner-controller/" + f for f in vf])], {})

IGNORE = [  # injected at runtime, never in git
  {"group": "admissionregistration.k8s.io", "kind": "ValidatingWebhookConfiguration", "jqPathExpressions": [".webhooks[]?.clientConfig.caBundle"]},
  {"group": "admissionregistration.k8s.io", "kind": "MutatingWebhookConfiguration", "jqPathExpressions": [".webhooks[]?.clientConfig.caBundle"]},
  {"group": "apiextensions.k8s.io", "kind": "CustomResourceDefinition", "jqPathExpressions": [".spec.conversion.webhook.clientConfig.caBundle"]},
  {"group": "apiregistration.k8s.io", "kind": "APIService", "jsonPointers": ["/spec/caBundle"]},
]

def source(s, has_ref):
    k = s[0]
    if k == "dir":
        _, path, inc, exc, rec = s
        d = {}
        if inc: d["include"] = inc
        if exc: d["exclude"] = exc
        if rec: d["recurse"] = True
        o = {"repoURL": REPO, "targetRevision": rev, "path": path}
        if d: o["directory"] = d
        return o
    if k == "kustomize":
        return {"repoURL": REPO, "targetRevision": rev, "path": s[1]}
    _, url, chart, ver, rel, vfs = s
    h = {"releaseName": rel, "valueFiles": ["$repo/" + v for v in vfs]}
    if chart == "gha-runner-scale-set":
        # The chart finds the controller's ServiceAccount with `lookup`, which is
        # always empty under helm template (what Argo CD runs); name it instead.
        h["valuesObject"] = {"controllerServiceAccount": {"name": "arc-gha-rs-controller", "namespace": "arc-systems"}}
    return {"repoURL": url, "chart": chart, "targetRevision": ver, "helm": h}

def app(name, ns, wave, srcs, extra):
    helm = any(s[0] == "helm" for s in srcs)
    sources = [source(s, helm) for s in srcs]
    if helm and not any(s[0] in ("dir", "kustomize") for s in srcs):
        sources.append({"repoURL": REPO, "targetRevision": rev, "ref": "repo"})
    elif helm:  # the git source doubles as the values ref
        for s in sources:
            if s.get("repoURL") == REPO: s["ref"] = "repo"; break
    opts = ["RespectIgnoreDifferences=true"]
    if extra.get("ssa"): opts.append("ServerSideApply=true")
    sp = {"syncOptions": opts}
    if name in auto: sp = {"automated": {"prune": False, "selfHeal": True}, **sp}
    a = {"apiVersion": "argoproj.io/v1alpha1", "kind": "Application",
         "metadata": {"name": name, "namespace": "argocd",
                      "annotations": {"argocd.argoproj.io/sync-wave": str(wave)}},
         "spec": {"project": "homelab-infra",
                  ("sources" if len(sources) > 1 else "source"): sources if len(sources) > 1 else sources[0],
                  "destination": {"server": "https://kubernetes.default.svc", "namespace": ns},
                  "ignoreDifferences": IGNORE + ([{"group": "actions.github.com", "kind": "AutoscalingRunnerSet",
                       # a hash of the Helm values, which include Argo's valuesObject; not a spec change
                       "jsonPointers": ["/metadata/annotations/actions.github.com~1values-hash"]}] if name.startswith("arc-") else []),
                  "syncPolicy": sp}}
    return a

project = {"apiVersion": "argoproj.io/v1alpha1", "kind": "AppProject",
  "metadata": {"name": "homelab-infra", "namespace": "argocd", "annotations": {"argocd.argoproj.io/sync-wave": "-5"}},
  "spec": {"description": "Cluster infrastructure under infra/ (Phase 2)",
           "sourceRepos": [REPO, "https://traefik.github.io/charts", "https://openbao.github.io/openbao-helm",
                           "https://charts.external-secrets.io", "https://kubernetes-sigs.github.io/descheduler/", "https://ceph.github.io/csi-charts",
                           "ghcr.io/actions/actions-runner-controller-charts",
                           "https://argoproj.github.io/argo-helm"],
           "destinations": [{"server": "https://kubernetes.default.svc", "namespace": "*"}],
           "clusterResourceWhitelist": [{"group": "*", "kind": "*"}]}}

HEADER = """# Phase 2: infra/ under Argo CD. Generated by argocd/tools/gen-infra-apps.py
# from one table so every Application has the same options; edit the table and regenerate. prune is off everywhere:
# removing a manifest from git leaves the live object (delete it after the merge).
# Helm releases keep their release names, so Argo adopts the live objects.
"""
groups = {
  "infra-project.yaml": [project],
  "infra-cluster.yaml": [k for k in APPS if k in ("infra-metallb", "infra-descheduler", "infra-kube-vip", "infra-coredns", "infra-cnpg-config", "infra-device-plugins", "infra-traefik")],
  "infra-secrets-storage.yaml": [k for k in APPS if k in ("infra-openbao", "infra-external-secrets", "infra-ceph-csi-rbd", "infra-ceph-csi-cephfs", "infra-ceph-csi", "infra-ceph-csi-operator", "infra-proxmox-csi")],
  "infra-ops.yaml": [k for k in APPS if k in ("infra-tailscale", "infra-monitoring", "infra-monitoring-ceph-mgr", "infra-arc", "infra-argocd-image-updater") or k.startswith("arc-")],
}
if AUTO_LIST:
    print(",".join(sorted(set(APPS) - AUTO_EXCLUDE))); sys.exit(0)
for fn, items in groups.items():
    docs = [i if isinstance(i, dict) else app(i, *APPS[i]) for i in items]
    with open(os.path.join(root, "argocd/apps", fn), "w") as f:
        f.write(HEADER + yaml.safe_dump_all(docs, sort_keys=False, width=200))
print("apps:", len(APPS), "auto:", sorted(auto & set(APPS)))
