#!/usr/bin/env bash
# k3s-upgrade.sh: rolling k3s upgrade, one minor version ("hop") at a time.
#
# Each hop moves the whole cluster to the latest patch release of the next
# minor version: servers one at a time, then agents one at a time. It replaces
# only /usr/local/bin/k3s and restarts the node's k3s unit. The systemd units
# (with all the flags, and the agents' k3s-node.service name) are left alone,
# which the k3s install script would not do.
#
# Runbook: Outline › Homelab › Deployment › "Runbook: k3s Upgrade (v1.25 → v1.36)"
#
# Every step is recorded in a state file. If the script stops (an error, a
# failed check, Ctrl-C), run it again with the same arguments and it picks up
# where it left off.
#
# Runs from a workstation with kubectl access to the cluster, root SSH to the
# nodes, and SSH to a Proxmox node (for VM snapshots). The nodes download the
# k3s binary from GitHub themselves.
# bash 3.2 compatible (macOS /bin/bash).
#
# Usage:
#   k3s-upgrade.sh [options]
#
# Options:
#   --plan            Show the current versions, the next hop and its pre-hop checks; change nothing.
#   --hops N          Do up to N hops in this run (default 1: one hop, then stop).
#   --all             Do every hop up to TARGET_MINOR.
#   --yes             Don't ask for confirmation before each hop.
#   --pin V           Use exactly V (e.g. v1.31.6+k3s1) for the hop to V's minor version, instead
#                     of the channel's latest. Repeatable; only applies to the matching hop, so it
#                     works with --hops/--all. Default pins: see DEFAULT_PINS. (--version is an alias.)
#   --drain MODE      auto (default): drain every node, servers included, on a hop that changes
#                     containerd's major version; otherwise drain nothing (a k3s restart keeps
#                     containers running). always: drain on every hop. never: don't drain.
#   --skip-gate NAME  Skip one pre-hop check (kube-vip, cert-manager, cnpg, cgroup, apis). Repeatable.
#   --no-snapshot     Skip the Proxmox VM snapshots and the etcd snapshot.
#   --state FILE      State file (default: ./k3s-upgrade.state). The log goes next to it.
#   --reset HOP       Forget all recorded progress for HOP (e.g. v1.26), then exit.
#   -h, --help        Show this help.
#
# Environment (defaults in brackets):
#   KUBE_CONTEXT     [homelab]   kubectl context
#   TARGET_MINOR     [36]        stop when every node is on 1.<TARGET_MINOR>
#   SSH_USER         [root]      user for SSH to the nodes
#   PVE_JUMP         [pve1]      Proxmox node to run pvesh on
#   BACKUP_STORAGE   [pbs]       vzdump target when a VM's storage can't snapshot (empty = stop instead)
#   BACKUP_TIMEOUT   [10800]     seconds to allow that backup
#   DRAIN_TIMEOUT    [600s]      kubectl drain timeout
#   SETTLE_SECONDS   [30]        wait after each node before the next
#   HOP_SETTLE       [300]       wait between hops when doing more than one
#   POD_SETTLE       [90]        wait after a node restart before checking its pods
#   POD_STABLE       [60]        then its pods must stay Ready, with no restarts, this long
#   VIP / VIP_LEASE  [192.168.10.30 / plndr-cp-lock]  kube-vip address and lease. Each server is
#                                labelled kube-vip.homelab/exclude=true while k3s restarts there
#                                (needs infra/kube-vip/daemonset.yaml's affinity)
#   ETCD_SNAPSHOT_HOURS [0 12]  hours when k3s takes its scheduled etcd snapshot (default cron
#                                '0 */12 * * *', node local time)
#   SNAPSHOT_GUARD_MIN  [10]    don't restart a server within this many minutes of one
#   KUBEVIP_MIN      [0.8.0]     minimum kube-vip before any hop
#   CERTMANAGER_SPAN [15]       cert-manager 1.X is assumed to support k8s up to 1.(X+SPAN)
#   CNPG_SPAN        [7]         CloudNativePG 1.X is assumed to support k8s up to 1.(X+SPAN)
#   DEFAULT_PINS     [v1.31.6+k3s1]  built-in pins. v1.31.6 is the first k3s with containerd 2.0
#                    (v1.31.5: 1.7.23; channel latest v1.31.14: 2.1.5), so containerd goes
#                    1.7 → 2.0 rather than straight to 2.1. Set empty to drop.
#   SNAPSHOT_DIR     [./snapshots]  where each hop's etcd snapshot is copied to on this machine.
#                    It holds every Secret in the cluster: keep it out of git (it's gitignored).
#   The two *_SPAN rules are approximations of the projects' support matrices. Check the
#   real matrix when a gate is close; override with --skip-gate if you know better.
#
# Per hop, in order (each step checks the real system before acting):
#   resolve → gates → vm-snapshot → etcd-snapshot → stage → <each server> → <each agent> → verify → cleanup
#   Per node: [drain] → [server: out of kube-vip] → swap binary + restart → wait Ready on the new version → [uncordon]
#             → pods Ready, then stable (no restarts) for POD_STABLE seconds
#   (pods that already Failed or Succeeded are ignored)
#
# Rollback:
#   One node: the previous binary is kept as /usr/local/lib/k3s-upgrade/k3s-<old version>;
#     install it over /usr/local/bin/k3s and restart the unit. Only safe while the other
#     servers are still on the old version.
#   Whole cluster: restore the pre-<hop> etcd snapshot with the OLD binary (see the runbook).
#     A copy of each is in SNAPSHOT_DIR on this machine.
#   Last resort: the Proxmox snapshots pre-k3s-upgrade-<date>. The three server VMs must be
#     restored together (one alone splits etcd), and it also rolls back local-disk data.

set -uo pipefail

KUBE_CONTEXT="${KUBE_CONTEXT:-homelab}"
TARGET_MINOR="${TARGET_MINOR:-36}"
SSH_USER="${SSH_USER:-root}"
PVE_JUMP="${PVE_JUMP:-pve1}"
BACKUP_STORAGE="${BACKUP_STORAGE-pbs}"
BACKUP_TIMEOUT="${BACKUP_TIMEOUT:-10800}"
DRAIN_TIMEOUT="${DRAIN_TIMEOUT:-600s}"
SETTLE_SECONDS="${SETTLE_SECONDS:-30}"
POD_SETTLE="${POD_SETTLE:-90}"
POD_STABLE="${POD_STABLE:-60}"
VIP="${VIP:-192.168.10.30}"
VIP_LEASE="${VIP_LEASE:-plndr-cp-lock}"
ETCD_SNAPSHOT_HOURS="${ETCD_SNAPSHOT_HOURS:-0 12}"
SNAPSHOT_GUARD_MIN="${SNAPSHOT_GUARD_MIN:-10}"
HOP_SETTLE="${HOP_SETTLE:-300}"
KUBEVIP_MIN="${KUBEVIP_MIN:-0.8.0}"
CERTMANAGER_SPAN="${CERTMANAGER_SPAN:-15}"
CNPG_SPAN="${CNPG_SPAN:-7}"
DEFAULT_PINS="${DEFAULT_PINS-v1.31.6+k3s1}"
SNAPSHOT_DIR="${SNAPSHOT_DIR:-./snapshots}"
CHANNELS_URL="https://update.k3s.io/v1-release/channels"
LIBDIR="/usr/local/lib/k3s-upgrade"

STATE="./k3s-upgrade.state"
PLAN=0; YES=0; SNAPSHOT=1; RESET=""; HOPS=1; PINS="$DEFAULT_PINS"; DRAIN=auto; SKIP_GATES=","

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --plan) PLAN=1 ;;
    --hops) shift; HOPS="${1:?--hops needs a number}" ;;
    --all) HOPS=99 ;;
    --yes) YES=1 ;;
    --pin|--version) shift; PINS="$PINS ${1:?--pin needs a version}" ;;
    --drain) shift; DRAIN="${1:?--drain needs auto|always|never}"
             case "$DRAIN" in auto|always|never) ;; *) echo "--drain: auto, always or never" >&2; exit 1 ;; esac ;;
    --skip-gate) shift; SKIP_GATES="$SKIP_GATES${1:?--skip-gate needs a name},"  ;;
    --no-snapshot) SNAPSHOT=0 ;;
    --state) shift; STATE="${1:?--state needs a file}" ;;
    --reset) shift; RESET="${1:?--reset needs a hop, e.g. v1.26}" ;;
    -h|--help) usage 0 ;;
    *) echo "unknown argument: $1" >&2; usage 1 ;;
  esac
  shift
done
LOG="${STATE%.state}.log"
LOCK="$STATE.lock"

# ---------------------------------------------------------------- logging/state
ts()   { date '+%Y-%m-%d %H:%M:%S'; }
log()  { echo "$(ts) $*" | tee -a "$LOG"; }
CUR_KEY=""; CUR_PHASE=""
die() {
  log "ERROR: $*"
  [ -n "$CUR_KEY" ] && [ -n "$CUR_PHASE" ] && state_set "$CUR_KEY" "$CUR_PHASE" failed "$*"
  log "Stopped. Fix the problem and re-run the same command to resume (state: $STATE)."
  exit 1
}

# State file: append-only, tab-separated: time key phase status detail.
# key is a hop (v1.26) or a hop/node (v1.26/k3s-01). The current status of (key, phase) is its last line.
# The detail is flattened to one line: a multi-line die message must not split a record.
state_set() { printf '%s\t%s\t%s\t%s\t%s\n' "$(ts)" "$1" "$2" "$3" "$(printf '%s' "${4:-}" | tr '\n\t' '  ' | cut -c1-500)" >> "$STATE"; }
state_get() { [ -f "$STATE" ] || return 0
  awk -F'\t' -v k="$1" -v p="$2" '$2==k && $3==p {s=$4} END {print s}' "$STATE"; }
state_detail() { [ -f "$STATE" ] || return 0
  awk -F'\t' -v k="$1" -v p="$2" '$2==k && $3==p && $4=="done" {s=$5} END {print s}' "$STATE"; }

# step KEY PHASE FN ARGS...: run FN unless (KEY, PHASE) is already done; record the result.
# FN may print a detail line on fd 3 (kept in the state file).
step() {
  local key=$1 ph=$2; shift 2
  local s; s=$(state_get "$key" "$ph")
  [ "$s" = done ] && return 0
  CUR_KEY=$key; CUR_PHASE=$ph
  [ -n "$s" ] && log "$key: resuming $ph (was: $s)"
  state_set "$key" "$ph" running
  local detail
  { detail=$("$@" 3>&1 1>&4) || exit 1; } 4>&1
  state_set "$key" "$ph" done "$detail"
  CUR_PHASE=""
}

# ---------------------------------------------------------------- helpers
need() { command -v "$1" >/dev/null 2>&1 || { echo "required command not found: $1" >&2; exit 1; }; }
# --request-timeout: a hung API connection otherwise blocks a check for minutes (hop 10,
# k3s-01: 19 min of waiting with every pod Ready). Per-request, so drain is unaffected.
kubectl() { command kubectl --context "$KUBE_CONTEXT" --request-timeout=30s "$@"; }
# ver_ge A B: true if version A >= B
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }
minor_of() { echo "$1" | sed -E 's/^v?1\.([0-9]+).*/\1/'; }
skipped() { case "$SKIP_GATES" in *",$1,"*) return 0 ;; esac; return 1; }

node_ip()   { kubectl get node "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'; }
is_server() { [ "$(kubectl get node "$1" -o jsonpath='{.metadata.labels.node-role\.kubernetes\.io/control-plane}' 2>/dev/null)" = true ]; }
kubelet_ver() { kubectl get node "$1" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null; }

SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"
rsh()    { local n=$1; shift; ssh -n $SSH_OPTS "$SSH_USER@$(node_ip "$n")" "$@"; }
rsh_in() { local n=$1; shift; ssh $SSH_OPTS "$SSH_USER@$(node_ip "$n")" "$@"; }
pve()    { ssh -n $SSH_OPTS "$PVE_JUMP" "$@"; }

# The node's k3s systemd unit. Servers run k3s.service; agents run k3s-node.service here
# (k3s-agent.service on a stock install). k3s-02/03 have stray, disabled k3s-agent units,
# so pick by role, then by what's enabled.
k3s_unit() {
  if is_server "$1"; then echo k3s; return; fi
  rsh "$1" 'for u in k3s-node k3s-agent; do systemctl is-enabled -q $u 2>/dev/null && { echo $u; exit; }; done'
}
unit_active() { rsh "$1" "systemctl is-active -q $2 || { systemctl status --no-pager -n 5 $2 >&2; exit 1; }"; }
binary_ver()  { rsh "$1" "k3s --version 2>/dev/null | awk 'NR==1{print \$3}'"; }

node_ready() {
  local r; r=$(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].message}' 2>&1)
  [ "${r%% *}" = True ] || { echo "$1 Ready: $r" >&2; return 1; }
}
# readyz NODE PATH: the apiserver on NODE itself (not the VIP) answers PATH with "ok".
# --request-timeout: without it one hung connection to a server (hop 7, k3s-03) blocked a
# single check for minutes and used up the whole wait.
readyz() {
  local o; o=$(kubectl --server "https://$(node_ip "$1"):6443" --request-timeout=10s get --raw "$2" 2>&1)
  [ "$o" = ok ] || { echo "$1 $2: $(echo "$o" | tail -3)" >&2; return 1; }
}
api_ready()  { readyz "$1" /readyz; }
etcd_ready() { readyz "$1" /readyz/etcd; }
api_ver()    { kubectl --server "https://$(node_ip "$1"):6443" --request-timeout=10s get --raw /version 2>/dev/null \
                 | python3 -c 'import json,sys; print(json.load(sys.stdin)["gitVersion"])'; }
on_version() { local v; v=$(kubelet_ver "$1"); [ "$v" = "$2" ] || { echo "$1 kubelet reports ${v:-nothing}" >&2; return 1; }; }
api_on_version() { local v; v=$(api_ver "$1"); [ "$v" = "$2" ] || { echo "$1 apiserver reports ${v:-nothing}" >&2; return 1; }; }

servers() { kubectl get nodes -l node-role.kubernetes.io/control-plane=true -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort; }
workers() { kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort; }

# control_plane_healthy [EXCEPT]: every server (but EXCEPT) is Ready with its apiserver and etcd ready.
control_plane_healthy() {
  local s
  for s in $(servers); do
    [ "$s" = "${1:-}" ] && continue
    node_ready "$s" && api_ready "$s" && etcd_ready "$s" || return 1
  done
}

# wait_until SECONDS DESCRIPTION CMD...   (polls every 10s; dies on timeout)
# On timeout the predicate's last output (its stderr explains why) goes into the error.
wait_until() {
  local secs=$1 what=$2; shift 2
  local end=$(( $(date +%s) + secs )) out
  while ! out=$("$@" 2>&1); do
    [ "$(date +%s)" -ge "$end" ] && die "timed out after ${secs}s waiting for: $what
  last check said: $(echo "$out" | tail -5)"
    sleep 10
  done
}

# Every pod on NODE that hasn't finished is Ready. Failed and Succeeded pods (old Job runs,
# pods rejected at admission) are ignored: they never become Ready and aren't ours to fix here.
# Job pods are skipped: a CronJob that fires every minute always has a pod starting
# (wordpress-cron pulling curl:latest held hop 6 on k3s-06 for 15 min).
pods_on_node_ready() {
  kubectl get pods -A --field-selector "spec.nodeName=$1" -o json | python3 -c '
import json,sys
bad=[p["metadata"]["namespace"]+"/"+p["metadata"]["name"] for p in json.load(sys.stdin)["items"]
     if p["status"].get("phase") not in ("Succeeded","Failed")
     and not any(o.get("kind")=="Job" for o in p["metadata"].get("ownerReferences",[]))
     and not any(c["type"]=="Ready" and c["status"]=="True" for c in p["status"].get("conditions",[]))]
if bad: sys.stderr.write("not Ready: "+" ".join(bad[:10])+"\n")
sys.exit(1 if bad else 0)'
}

# "namespace/pod restarts" for every unfinished pod on NODE (sum over containers).
pod_restarts() {
  kubectl get pods -A --field-selector "spec.nodeName=$1" -o json | python3 -c '
import json,sys
for p in json.load(sys.stdin)["items"]:
    if p["status"].get("phase") in ("Succeeded","Failed"): continue
    if any(o.get("kind")=="Job" for o in p["metadata"].get("ownerReferences",[])): continue
    n=sum(c.get("restartCount",0) for c in p["status"].get("containerStatuses",[]) or [])
    print(p["metadata"]["namespace"]+"/"+p["metadata"]["name"], n)' | LC_ALL=C sort
}

# Pods on NODE stay Ready for POD_STABLE seconds with no container restarting. A pod can look
# Ready right after a k3s restart (its containers kept running) and fail a minute later, e.g.
# when the kubelet re-applies fsGroup to a volume (stoat's RabbitMQ cookie, hop 1).
pods_on_node_stable() {
  local before after changed
  pods_on_node_ready "$1" || return 1
  before=$(pod_restarts "$1")
  sleep "$POD_STABLE"
  pods_on_node_ready "$1" || return 1
  after=$(pod_restarts "$1")
  changed=$(LC_ALL=C join <(echo "$before") <(echo "$after") | awk '$3>$2{print $1" ("$2"->"$3")"}' | tr '\n' ' ')
  [ -z "$changed" ] || { echo "restarted while settling: $changed" >&2; return 1; }
}

# kube-vip: holder of the API VIP lease ("" if none).
vip_holder() { kubectl -n kube-system get lease "$VIP_LEASE" -o jsonpath='{.spec.holderIdentity}' 2>/dev/null; }
vip_moved_off() { local h; h=$(vip_holder); [ -n "$h" ] && [ "$h" != "$1" ] || { echo "lease held by ${h:-nobody}" >&2; return 1; }; }
vip_answers() { command kubectl --context "$KUBE_CONTEXT" --server "https://$VIP:6443" --request-timeout=3s get --raw /readyz >/dev/null 2>&1 || { echo "VIP $VIP not answering" >&2; return 1; }; }

# kube-vip on servers other than NODE: how many pods are Ready.
vip_others_ready() {
  local n
  n=$(kubectl -n kube-system get pods -l name=kube-vip-ds -o json | python3 -c '
import json,sys
print(sum(1 for p in json.load(sys.stdin)["items"]
          if p["spec"].get("nodeName")!=sys.argv[1]
          and any(c["type"]=="Ready" and c["status"]=="True" for c in p["status"].get("conditions",[]))))' "$1")
  [ "${n:-0}" -ge 1 ] || { echo "no Ready kube-vip pod on another server" >&2; return 1; }
}
vip_pod_gone() {
  [ -z "$(kubectl -n kube-system get pods -l name=kube-vip-ds --field-selector "spec.nodeName=$1" -o name 2>/dev/null)" ] \
    || { echo "kube-vip pod still on $1" >&2; return 1; }
}

# Take server NODE out of the kube-vip election before k3s restarts there. kube-vip keeps
# advertising the VIP while the local apiserver is down, and if the pod is merely deleted
# the DaemonSet recreates it on the same node, where it can win the lease straight back
# (hop 2). The DaemonSet's affinity excludes nodes labelled kube-vip.homelab/exclude=true,
# so the pod goes away and stays away until vip_restore.
vip_move_off() {
  local n=$1
  wait_until 120 "a kube-vip pod Ready on another server" vip_others_ready "$n"
  kubectl label node "$n" kube-vip.homelab/exclude=true --overwrite >/dev/null || die "$n: couldn't label it kube-vip.homelab/exclude"
  wait_until 120 "kube-vip pod to leave $n" vip_pod_gone "$n"
  wait_until 90 "VIP lease to leave $n" vip_moved_off "$n"
  wait_until 60 "VIP $VIP answering" vip_answers
  log "$n out of the kube-vip election; VIP on $(vip_holder)"
}

# Minutes from now to the nearest scheduled k3s etcd snapshot (past or future), by this
# machine's clock, which is assumed to match the nodes' time zone.
minutes_to_snapshot() {
  local now h d best=1440
  now=$(( 10#$(date +%H) * 60 + 10#$(date +%M) ))
  for h in $ETCD_SNAPSHOT_HOURS; do
    d=$(( now - h * 60 )); [ $d -lt 0 ] && d=$(( -d ))
    [ $d -gt 720 ] && d=$(( 1440 - d ))
    [ $d -lt $best ] && best=$d
  done
  echo "$best"
}

# Hop 3: restarting k3s-01 at 00:00, while k3s's scheduled etcd snapshot ran on every server
# (and the midnight CronJobs started), stalled etcd long enough for kube-controller-manager
# to lose its lease; k3s exits on that, two servers went down and etcd lost quorum for ~70 s.
# So a server is never restarted within SNAPSHOT_GUARD_MIN minutes of a scheduled snapshot.
wait_for_snapshot_window() {
  local m
  while m=$(minutes_to_snapshot); [ "$m" -lt "$SNAPSHOT_GUARD_MIN" ]; do
    log "$1: within ${m} min of k3s's scheduled etcd snapshot ($ETCD_SNAPSHOT_HOURS h); waiting"
    sleep 60
  done
}

# Put NODE back in the kube-vip election (no-op if it was never taken out).
vip_restore() {
  local n=$1
  [ -n "$(kubectl get node "$n" -o jsonpath='{.metadata.labels.kube-vip\.homelab/exclude}' 2>/dev/null)" ] || return 0
  kubectl label node "$n" kube-vip.homelab/exclude- >/dev/null || die "$n: couldn't remove the kube-vip.homelab/exclude label"
  log "$n back in the kube-vip election"
}

# Every node's kubelet version, "node version" per line.
node_versions() {
  kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.nodeInfo.kubeletVersion}{"\n"}{end}' | sort
}

# The pinned version for minor MINOR, if any (the last --pin for it wins).
pin_for() {
  local p r=""
  for p in $PINS; do [ "$(minor_of "$p")" = "$1" ] && r=$p; done
  echo "$r"
}

# Latest k3s release in the v1.<minor> channel.
channel_latest() {
  curl -fsSL "$CHANNELS_URL" | python3 -c '
import json,sys
m=[c.get("latest","") for c in json.load(sys.stdin)["data"] if c["name"]=="v1."+sys.argv[1]]
print(m[0] if m else "")' "$1"
}

# ---------------------------------------------------------------- drain (from k3s-os-upgrade.sh)
# Pods on NODE that a drain would be blocked by (PDB with 0 disruptions allowed), and
# pods pinned to NODE by local-path volumes. Prints "pdb ns/pod (pdb-name)" / "pinned ns/pod".
drain_blockers() {
  local node=$1
  { kubectl get pods -A --field-selector "spec.nodeName=$node" -o json
    echo '#SPLIT#'
    kubectl get pdb -A -o json
    echo '#SPLIT#'
    kubectl get pv -o json
  } | python3 -c '
import json,sys
pods_s,pdb_s,pv_s=sys.stdin.read().split("#SPLIT#")
pods=json.loads(pods_s)["items"]; pdbs=json.loads(pdb_s)["items"]; pvs=json.loads(pv_s)["items"]
local={}
for pv in pvs:
    c=pv["spec"].get("claimRef") or {}
    if pv["spec"].get("storageClassName")=="local-path" or "local" in pv["spec"] or "hostPath" in pv["spec"]:
        local[(c.get("namespace"),c.get("name"))]=True
for p in pods:
    ns=p["metadata"]["namespace"]; name=p["metadata"]["name"]; lbl=p["metadata"].get("labels",{})
    if any(o["kind"]=="DaemonSet" for o in p["metadata"].get("ownerReferences",[])): continue
    for d in pdbs:
        if d["metadata"]["namespace"]!=ns: continue
        sel=d["spec"].get("selector",{}).get("matchLabels",{})
        if sel and all(lbl.get(k)==v for k,v in sel.items()) and d.get("status",{}).get("disruptionsAllowed",1)==0:
            cnpg=lbl.get("cnpg.io/cluster")
            print("pdb %s/%s (%s)%s" % (ns,name,d["metadata"]["name"], " cnpg=%s" % cnpg if cnpg else ""))
    for v in p["spec"].get("volumes",[]):
        c=v.get("persistentVolumeClaim")
        if c and (ns,c["claimName"]) in local: print("pinned %s/%s" % (ns,name)); break
'
}

# CNPG primary of cluster NS/CLUSTER is on NODE: promote a Ready replica on another node
# (a switchover: a few seconds of write downtime) and wait until it is the primary.
cnpg_move_primary() {
  local ns=$1 cluster=$2 node=$3 target
  target=$(kubectl -n "$ns" get pods -l "cnpg.io/cluster=$cluster" -o json | python3 -c '
import json,sys
node=sys.argv[1]
for p in json.load(sys.stdin)["items"]:
    l=p["metadata"].get("labels",{})
    role=l.get("cnpg.io/instanceRole") or l.get("role")
    ready=any(c["type"]=="Ready" and c["status"]=="True" for c in p["status"].get("conditions",[]))
    if role=="replica" and ready and p["spec"].get("nodeName")!=node:
        print(p["metadata"]["name"]); break' "$node")
  [ -n "$target" ] || die "$ns/$cluster: primary is on $node and there is no Ready replica on another node to promote"
  log "$ns/$cluster: switching the primary over to $target (on $(kubectl -n "$ns" get pod "$target" -o jsonpath='{.spec.nodeName}'))"
  kubectl -n "$ns" patch cluster "$cluster" --type merge --subresource status \
    -p "{\"status\":{\"targetPrimary\":\"$target\"}}" >/dev/null || die "$ns/$cluster: switchover patch failed"
  wait_until 300 "$ns/$cluster primary to be $target" cnpg_primary_is "$ns" "$cluster" "$target"
  wait_until 300 "$ns/$cluster healthy" cnpg_healthy "$ns" "$cluster"
}
cnpg_primary_is() {
  local cur; cur=$(kubectl -n "$1" get cluster "$2" -o jsonpath='{.status.currentPrimary}')
  [ "$cur" = "$3" ] || { echo "current primary: ${cur:-none}" >&2; return 1; }
}
cnpg_healthy() {
  local ph; ph=$(kubectl -n "$1" get cluster "$2" -o jsonpath='{.status.phase} {.status.readyInstances}/{.status.instances}')
  case "$ph" in "Cluster in healthy state "*) ;; *) echo "$ph" >&2; return 1 ;; esac
  local r=${ph##* }; [ "${r%/*}" = "${r#*/}" ] || { echo "$ph" >&2; return 1; }
}

drain_node() {
  local n=$1 blockers line ns cluster
  blockers=$(drain_blockers "$n") || die "$n: could not evaluate drain blockers"
  # CNPG primaries (their PDB allows no evictions): switch over to a replica elsewhere first.
  for line in $(echo "$blockers" | sed -nE 's/^pdb ([^/]+)\/[^ ]+ \([^)]*\) cnpg=(.+)$/\1:\2/p' | sort -u); do
    ns=${line%%:*} cluster=${line#*:}
    cnpg_move_primary "$ns" "$cluster" "$n"
  done
  [ -z "$line" ] || blockers=$(drain_blockers "$n") || die "$n: could not evaluate drain blockers"
  if echo "$blockers" | grep -q '^pdb '; then
    die "$n: drain would be blocked by PodDisruptionBudgets:
$(echo "$blockers" | grep '^pdb ' | sed 's/^pdb /    /')
  Move the protected pod(s) off $n first (for a CNPG primary: promote a replica on another
  node), or re-run with --drain never, then re-run this script."
  fi
  echo "$blockers" | grep '^pinned ' | sed "s/^pinned /    $n: pinned by a local volume, will be down: /" | tee -a "$LOG"
  kubectl cordon "$n" >/dev/null || die "$n: cordon failed"
  log "$n: draining (timeout $DRAIN_TIMEOUT)"
  kubectl drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout="$DRAIN_TIMEOUT" 2>&1 \
    | grep -vE '^(evicting pod|pod/.* evicted)' | tee -a "$LOG"
  [ "${PIPESTATUS[0]}" = 0 ] || die "$n: drain failed (see above). The node is still cordoned."
}

# ---------------------------------------------------------------- Proxmox (from k3s-os-upgrade.sh)
vm_locate() {
  pve "pvesh get /cluster/resources --type vm --output-format json" | python3 -c '
import json,sys
m=[v for v in json.load(sys.stdin) if v.get("name")==sys.argv[1] and v.get("type")=="qemu"]
print("%s %s" % (m[0]["vmid"], m[0]["node"]) if len(m)==1 else "")' "$1"
}

# pve_task HOST TIMEOUT DESCRIPTION "pvesh create ..."
pve_task() {
  local host=$1 timeout=$2 what=$3 cmd=$4 out upid
  out=$(pve "$cmd" 2>&1) || die "$what: could not start ($out)"
  upid=$(printf '%s\n' "$out" | grep -oE 'UPID:[^ "]+' | head -1)
  if [ -z "$upid" ]; then
    printf '%s\n' "$out" | grep -q 'TASK OK' && return 0
    die "$what failed: $(printf '%s\n' "$out" | tail -3)"
  fi
  local end=$(( $(date +%s) + timeout )) st
  while :; do
    st=$(pve "pvesh get /nodes/$host/tasks/$upid/status --output-format json" \
         | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("status",""), d.get("exitstatus",""))') || st="? ?"
    case "$st" in
      "stopped OK") return 0 ;;
      stopped*) die "$what failed: ${st#stopped }" ;;
    esac
    [ "$(date +%s)" -ge "$end" ] && die "$what still running after ${timeout}s (task $upid)"
    sleep 10
  done
}

# One rollback point per VM for the whole upgrade: skipped if any pre-k3s-upgrade-* exists.
vm_snapshot() {
  local n=$1 loc vmid host name cap
  loc=$(vm_locate "$n") || die "could not query Proxmox via $PVE_JUMP"
  [ -n "$loc" ] || die "$n: no unique Proxmox VM named $n found"
  vmid=${loc% *}; host=${loc#* }
  name="pre-k3s-upgrade-$(date +%Y%m%d)"
  if pve "pvesh get /nodes/$host/qemu/$vmid/snapshot --output-format json" | grep -q '"name":"pre-k3s-upgrade-'; then
    log "$n: Proxmox snapshot pre-k3s-upgrade-* already exists on VM $vmid"
    return 0
  fi
  cap=$(pve "pvesh get /nodes/$host/qemu/$vmid/feature --feature snapshot --output-format json" \
        | python3 -c 'import json,sys; print(json.load(sys.stdin).get("hasFeature",0))') || die "$n: could not query snapshot support for VM $vmid"
  if [ "$cap" = 1 ]; then
    log "$n: taking Proxmox snapshot $name of VM $vmid on $host"
    pve_task "$host" 600 "snapshot of VM $vmid" \
      "pvesh create /nodes/$host/qemu/$vmid/snapshot --snapname $name --description 'before k3s-upgrade.sh'"
  elif [ -n "$BACKUP_STORAGE" ]; then
    log "$n: VM $vmid's storage doesn't support snapshots; backing it up to '$BACKUP_STORAGE' instead"
    pve_task "$host" "$BACKUP_TIMEOUT" "vzdump of VM $vmid to $BACKUP_STORAGE" \
      "pvesh create /nodes/$host/vzdump --vmid $vmid --storage $BACKUP_STORAGE --mode snapshot --notes-template 'pre-k3s-upgrade {{guestname}}'"
  else
    die "$n: VM $vmid's storage doesn't support snapshots and BACKUP_STORAGE is empty (or use --no-snapshot)"
  fi
}

# ---------------------------------------------------------------- gates
# Versions of the components we run ourselves, "name version" per line.
component_versions() {
  kubectl get deploy,ds -A -o json | python3 -c '
import json,sys,re
want={"kube-vip":"kube-vip/kube-vip:","cert-manager":"cert-manager-controller:",
      "cnpg":"cloudnative-pg/cloudnative-pg:","metallb":"metallb/controller:"}
seen={}
for o in json.load(sys.stdin)["items"]:
    for c in o["spec"]["template"]["spec"]["containers"]:
        for k,pat in want.items():
            if pat in c["image"]:
                m=re.search(r":v?([0-9]+\.[0-9]+(\.[0-9]+)?)", c["image"])
                if m: seen[k]=m.group(1)
for k in want: print(k, seen.get(k,"absent"))'
}
comp() { echo "$COMPONENTS" | awk -v k="$1" '$1==k{print $2}'; }

# Removed APIs still being requested, from the apiserver's own counter (since its last restart),
# for anything removed in 1.<target> or earlier. Plus Helm release manifests.
removed_api_users() {
  local tm=$1 metrics
  metrics=$(kubectl get --raw /metrics 2>&1) || { echo "  could not read apiserver /metrics: $(echo "$metrics" | tail -1)"; return 0; }
  echo "$metrics" | grep '^apiserver_requested_deprecated_apis' | python3 -c '
import sys,re
tm=int(sys.argv[1])
for l in sys.stdin:
    r=re.search(r"removed_release=\"1\.([0-9]+)\"",l)
    if r and int(r.group(1))<=tm: print("  in use: "+l.split("}")[0].split("{")[1])' "$tm"
  command -v helm >/dev/null 2>&1 || return 0
  local r ns
  helm --kube-context "$KUBE_CONTEXT" list -A 2>/dev/null | awk 'NR>1{print $1, $2}' | while read -r r ns; do
    helm --kube-context "$KUBE_CONTEXT" get manifest "$r" -n "$ns" 2>/dev/null \
      | grep -E '^apiVersion: *(autoscaling/v2beta|flowcontrol\.apiserver\.k8s\.io/v1beta|storage\.k8s\.io/v1beta1|policy/v1beta1|batch/v1beta1)' \
      | sed "s|^|  helm release $ns/$r: |"
  done
}

# gate_report TARGET_MINOR: prints "FAIL name: why" / "ok name: ..." / "skip name" lines.
gate_report() {
  local tm=$1 v mi bad n
  COMPONENTS=$(component_versions) || { echo "FAIL components: could not list deployments"; return; }

  v=$(comp kube-vip)
  if skipped kube-vip; then echo "skip kube-vip"
  elif [ "$v" = absent ]; then echo "ok   kube-vip: not found (no VIP?)"
  elif ver_ge "$v" "$KUBEVIP_MIN"; then echo "ok   kube-vip $v"
  else echo "FAIL kube-vip $v < $KUBEVIP_MIN: upgrade kube-system/kube-vip-ds first; it holds the API VIP every agent uses"; fi

  v=$(comp cert-manager); mi=$(minor_of "$v")
  if skipped cert-manager; then echo "skip cert-manager"
  elif [ "$v" = absent ]; then echo "ok   cert-manager: not found"
  elif [ $((mi + CERTMANAGER_SPAN)) -ge "$tm" ]; then echo "ok   cert-manager $v (assumed good to 1.$((mi + CERTMANAGER_SPAN)))"
  else echo "FAIL cert-manager $v is assumed to support k8s only up to 1.$((mi + CERTMANAGER_SPAN)): upgrade it before moving to 1.$tm (check its support matrix)"; fi

  v=$(comp cnpg); mi=$(minor_of "$v")
  if skipped cnpg; then echo "skip cnpg"
  elif [ "$v" = absent ]; then echo "ok   cnpg: not found"
  elif [ $((mi + CNPG_SPAN)) -ge "$tm" ]; then echo "ok   cnpg $v (assumed good to 1.$((mi + CNPG_SPAN)))"
  else echo "FAIL cnpg $v is assumed to support k8s only up to 1.$((mi + CNPG_SPAN)): upgrade CloudNativePG before moving to 1.$tm (check its support matrix)"; fi

  echo "info metallb $(comp metallb) (no gate; upgrade to a current 0.15.x along the way)"

  if skipped cgroup; then echo "skip cgroup"
  elif [ "$tm" -ge 35 ]; then
    bad=""
    for n in $(servers) $(workers); do
      [ "$(rsh "$n" 'stat -fc %T /sys/fs/cgroup' 2>/dev/null)" = cgroup2fs ] || bad="$bad $n"
    done
    if [ -n "$bad" ]; then echo "FAIL cgroup: Kubernetes 1.35+ needs cgroup v2; not on v2:$bad"
    else echo "ok   cgroup v2 on all nodes"; fi
  fi

  if skipped apis; then echo "skip apis"
  else
    bad=$(removed_api_users "$tm")
    if [ -n "$bad" ]; then echo "FAIL apis: removed APIs still in use:"; echo "$bad"
    else echo "ok   no removed APIs in use (apiserver counter + Helm releases; kubent/pluto see more)"; fi
  fi
}

# ---------------------------------------------------------------- hop steps
# Each prints an optional detail on fd 3.

do_resolve() {
  local hop=$1 minor=$2 v
  v=$(pin_for "$minor")
  if [ -n "$v" ]; then log "$hop: pinned"
  else v=$(channel_latest "$minor") || die "could not read $CHANNELS_URL"; fi
  [ -n "$v" ] || die "no k3s release found for v1.$minor"
  [ "$(minor_of "$v")" = "$minor" ] || die "$v is not a 1.$minor release"
  log "$hop: using $v"
  echo "$v" >&3
}

do_gates() {
  local hop=$1 tm=$2 rep
  rep=$(gate_report "$tm")
  echo "$rep" | sed "s/^/    /" | tee -a "$LOG"
  echo "$rep" | grep -q '^FAIL' && die "$hop: pre-hop checks failed (see above). Fix them, or --skip-gate NAME if you've checked."
  return 0
}

do_vm_snapshots() {
  local n
  if [ "$SNAPSHOT" = 0 ]; then log "VM snapshots disabled (--no-snapshot)"; return 0; fi
  for n in $(servers) $(workers); do vm_snapshot "$n"; done
}

do_etcd_snapshot() {
  local hop=$1 s name out file
  if [ "$SNAPSHOT" = 0 ]; then log "$hop: etcd snapshot disabled (--no-snapshot)"; return 0; fi
  s=$(servers | head -1)
  name="pre-$hop"
  file=$(rsh "$s" "ls -t /var/lib/rancher/k3s/server/db/snapshots/$name-* 2>/dev/null | head -1")
  if [ -n "$file" ]; then
    log "$hop: etcd snapshot $file already exists on $s"
  else
    out=$(rsh "$s" "k3s etcd-snapshot save --name $name" 2>&1) || die "$hop: etcd snapshot on $s failed:
$(echo "$out" | tail -5)"
    file=$(rsh "$s" "ls -t /var/lib/rancher/k3s/server/db/snapshots/$name-* 2>/dev/null | head -1")
    [ -n "$file" ] || die "$hop: etcd snapshot command succeeded but no $name-* file on $s:
$(echo "$out" | tail -5)"
    log "$hop: etcd snapshot saved on $s: $file"
  fi
  # The copy on k3s-01 goes down with k3s-01; keep one here too. It contains every Secret.
  ( umask 077; mkdir -p "$SNAPSHOT_DIR" ) || die "cannot create $SNAPSHOT_DIR"
  chmod 700 "$SNAPSHOT_DIR"
  scp -q $SSH_OPTS "$SSH_USER@$(node_ip "$s"):$file" "$SNAPSHOT_DIR/" \
    || die "$hop: could not copy $file from $s to $SNAPSHOT_DIR"
  chmod 600 "$SNAPSHOT_DIR/$(basename "$file")"
  log "$hop: copied to $SNAPSHOT_DIR/$(basename "$file")"
  echo "$s:$file" >&3
}

# Download and checksum the release binary on every node, into $LIBDIR/k3s-<version>.
STAGE_SCRIPT='set -e
V=$1; VU=$(echo "$V" | sed "s/+/%2B/g"); D='"$LIBDIR"'; F=$D/k3s-$V
mkdir -p $D
if [ -x $F ] && $F --version 2>/dev/null | head -1 | grep -q " $V "; then echo already; exit 0; fi
curl -fsSL --retry 3 -o $F.tmp https://github.com/k3s-io/k3s/releases/download/$VU/k3s
want=$(curl -fsSL --retry 3 https://github.com/k3s-io/k3s/releases/download/$VU/sha256sum-amd64.txt | awk '"'"'$2=="k3s"{print $1}'"'"')
have=$(sha256sum $F.tmp | cut -d" " -f1)
[ -n "$want" ] && [ "$want" = "$have" ] || { echo "checksum mismatch: want $want have $have"; rm -f $F.tmp; exit 1; }
chmod 0755 $F.tmp && mv $F.tmp $F
$F --version | head -1'

do_stage() {
  local hop=$1 v=$2 n out
  for n in $(servers) $(workers); do
    out=$(printf '%s\n' "$STAGE_SCRIPT" | rsh_in "$n" "sh -s -- '$v'" 2>&1) || die "$n: staging $v failed: $out"
    log "$n: staged $v ($(echo "$out" | tail -1))"
  done
  # containerd major version before and after, judged on the first agent
  local a old new
  a=$(workers | head -1)
  old=$(rsh "$a" "k3s ctr --version 2>/dev/null" | grep -oE 'v[0-9]+\.[0-9]+' | head -1)
  new=$(rsh "$a" "$LIBDIR/k3s-$v ctr --version 2>/dev/null" | grep -oE 'v[0-9]+\.[0-9]+' | head -1)
  log "$hop: containerd ${old:-?} -> ${new:-?}"
  echo "${old:-?} ${new:-?}" >&3
}

# Should nodes be drained this hop? (servers and agents alike)
hop_drains() {
  local hop=$1 ctrd old new
  case "$DRAIN" in always) return 0 ;; never) return 1 ;; esac
  ctrd=$(state_detail "$hop" stage); old=${ctrd% *}; new=${ctrd#* }
  [ "$old" = "?" ] || [ "$new" = "?" ] && return 0          # unknown: be safe
  [ "$(echo "$old" | cut -d. -f1)" != "$(echo "$new" | cut -d. -f1)" ]
}

# upgrade_node HOP VERSION NODE DRAIN(0|1)
upgrade_node() {
  local hop=$1 v=$2 n=$3 drain=$4 key="$1/$3"
  [ "$(state_get "$key" done)" = done ] && return 0
  CUR_KEY=$key; CUR_PHASE=precheck
  local unit old
  unit=$(k3s_unit "$n"); [ -n "$unit" ] || die "$n: can't find its k3s unit (k3s / k3s-node / k3s-agent)"
  log "=== $n ($unit)"

  if on_version "$n" "$v" 2>/dev/null && [ "$(binary_ver "$n")" = "$v" ]; then
    log "$n: already running $v"
  elif [ "$(binary_ver "$n")" = "$v" ]; then
    # Resuming: the binary was swapped but the node isn't up on it yet. Start/restart k3s
    # and fall through to the waits; don't demand that this node is healthy first.
    log "$n: binary is already $v but the node isn't running it yet; restarting $unit"
    rsh "$n" "systemctl restart $unit" || die "$n: restart of $unit failed"
  else
    # Only the OTHER servers have to be healthy: this one may be the one being recovered.
    control_plane_healthy "$n" || die "control plane not healthy (apart from $n); not starting $n
  $(control_plane_healthy "$n" 2>&1 >/dev/null | tail -3)"
    if [ "$drain" = 1 ] && [ "$(state_get "$key" drain)" != done ]; then
      CUR_PHASE=drain; state_set "$key" drain running
      drain_node "$n"
      state_set "$key" drain done
    fi
    if is_server "$n"; then CUR_PHASE=window; wait_for_snapshot_window "$n"; CUR_PHASE=vip; vip_move_off "$n"; fi
    CUR_PHASE=swap; state_set "$key" swap running
    old=$(binary_ver "$n")
    rsh "$n" "set -e; [ -x $LIBDIR/k3s-$v ]; if [ -n '$old' ] && [ ! -e $LIBDIR/k3s-$old ]; then cp -p /usr/local/bin/k3s $LIBDIR/k3s-$old; fi; \
      install -m 0755 $LIBDIR/k3s-$v /usr/local/bin/k3s; systemctl restart $unit" \
      || die "$n: binary swap or restart of $unit failed.
  Previous binary: $LIBDIR/k3s-$old on the node. To go back:
    ssh $SSH_USER@$(node_ip "$n") 'install -m 0755 $LIBDIR/k3s-$old /usr/local/bin/k3s && systemctl restart $unit'"
    log "$n: $old -> $v, $unit restarted"
    state_set "$key" swap done "$old"
  fi

  CUR_PHASE=verify
  wait_until 300 "$n $unit active" unit_active "$n" "$unit"
  wait_until 600 "$n Ready" node_ready "$n"
  wait_until 300 "$n kubelet reporting $v" on_version "$n" "$v"
  if is_server "$n"; then
    wait_until 300 "$n apiserver /readyz" api_ready "$n"
    wait_until 300 "$n etcd /readyz/etcd" etcd_ready "$n"
    wait_until 120 "$n apiserver reporting $v" api_on_version "$n" "$v"
    vip_restore "$n"
  fi
  wait_until 300 "control plane healthy" control_plane_healthy

  if [ "$(state_get "$key" drain)" = done ] && [ "$(state_get "$key" uncordon)" != done ]; then
    CUR_PHASE=uncordon
    kubectl uncordon "$n" >/dev/null || die "$n: uncordon failed"
    state_set "$key" uncordon done
  fi
  CUR_PHASE=pods
  # Give probes time to catch up before trusting "Ready", then require it to hold.
  sleep "$POD_SETTLE"
  wait_until 900 "all pods on $n Ready" pods_on_node_ready "$n"
  wait_until 600 "pods on $n Ready and not restarting for ${POD_STABLE}s" pods_on_node_stable "$n"
  CUR_PHASE=""
  state_set "$key" done done "$v"
  log "$n: on $v, all pods Ready"
  sleep "$SETTLE_SECONDS"
}

do_verify() {
  local hop=$1 v=$2 n bad=""
  for n in $(servers) $(workers); do on_version "$n" "$v" || bad="$bad $n($(kubelet_ver "$n"))"; done
  [ -z "$bad" ] || die "$hop: not every node is on $v:$bad"
  for n in $(servers); do api_on_version "$n" "$v" || die "$hop: apiserver on $n is not $v"; done
  control_plane_healthy || die "$hop: control plane not healthy"
  local notok
  notok=$(kubectl get pods -A --no-headers 2>/dev/null | awk '$4!="Running" && $4!="Completed"' | wc -l | tr -d ' ')
  log "$hop: all nodes on $v; $notok pods not Running/Completed (check: kubectl --context $KUBE_CONTEXT get pods -A | grep -vE 'Running|Completed')"
}

# Keep only this hop's binary and the one before it on each node.
do_cleanup() {
  local hop=$1 v=$2 n prev
  prev=$(state_detail "$hop/$(servers | head -1)" swap)
  if [ -z "$prev" ]; then log "$hop: previous version unknown; leaving $LIBDIR as is"; return 0; fi
  for n in $(servers) $(workers); do
    rsh "$n" "cd $LIBDIR 2>/dev/null && for f in k3s-v*; do [ \"\$f\" = 'k3s-$v' ] || [ \"\$f\" = 'k3s-$prev' ] || rm -f \"\$f\"; done" \
      || log "$n: cleanup of $LIBDIR failed (harmless)"
  done
}

# ---------------------------------------------------------------- per-hop driver
# Current position: echoes "low_minor high_minor high_version".
cluster_position() {
  node_versions | python3 -c '
import sys,re
vs=[l.split()[1] for l in sys.stdin if l.strip()]
key=lambda v: [int(x) for x in re.findall(r"[0-9]+",v)]
mins=[int(re.match(r"v1\.([0-9]+)",v).group(1)) for v in vs]
print(min(mins), max(mins), max(vs,key=key))'
}

describe() {
  local lo hi hiv tm hop v
  read -r lo hi hiv <<EOF
$(cluster_position)
EOF
  echo "Context: $KUBE_CONTEXT   target: 1.$TARGET_MINOR   state: $STATE"
  node_versions | sed 's/^/  /'
  if [ "$lo" -ge "$TARGET_MINOR" ] && [ "$lo" = "$hi" ]; then echo "→ every node is on 1.$lo; nothing to do"; return 0; fi
  if [ "$lo" != "$hi" ]; then tm=$hi; echo "→ hop v1.$tm is in progress (nodes on mixed versions); a run finishes it"
  else tm=$((lo + 1)); fi
  hop="v1.$tm"
  v=$(state_detail "$hop" resolve); [ -n "$v" ] || v=$(pin_for "$tm"); [ -n "$v" ] || v=$(channel_latest "$tm")
  echo "→ next hop: $hop = $v; then $(( TARGET_MINOR - tm )) more to 1.$TARGET_MINOR"
  echo "  pre-hop checks for 1.$tm:"
  gate_report "$tm" | sed 's/^/    /'
  case "$DRAIN" in
    auto) echo "  every node drained only if this hop changes containerd's major version (known after staging)" ;;
    always) echo "  every node is drained" ;;
    never) echo "  no drains" ;;
  esac
  local s n
  for n in $(servers) $(workers); do
    s=$(state_get "$hop/$n" done); [ -n "$s" ] && echo "  $n: $s for $hop"
  done
  [ "$SNAPSHOT" = 1 ] && echo "  snapshots: Proxmox pre-k3s-upgrade-* (once per VM), etcd pre-$hop (copied to $SNAPSHOT_DIR)"
  return 0
}

run_hop() {
  local lo hi hiv tm hop v
  read -r lo hi hiv <<EOF
$(cluster_position)
EOF
  if [ "$lo" -ge "$TARGET_MINOR" ] && [ "$lo" = "$hi" ]; then
    log "every node is on 1.$lo (target 1.$TARGET_MINOR); done"; return 1
  fi
  if [ "$lo" != "$hi" ]; then
    tm=$hi
    hop="v1.$tm"
    [ -n "$(state_detail "$hop" resolve)" ] || state_set "$hop" resolve done "$hiv"
    log "$hop: nodes are on mixed versions; finishing this hop"
  else
    tm=$((lo + 1)); hop="v1.$tm"
    [ "$(minor_of "$hiv")" -lt "$TARGET_MINOR" ] || return 1
  fi
  if [ -z "$(state_get "$hop" gates)" ] && [ "$YES" != 1 ]; then
    [ -t 0 ] || die "not running interactively; pass --yes"
    echo; describe; echo
    printf 'Start hop %s? [y/N] ' "$hop"
    local a; read -r a
    case "$a" in y|Y|yes) ;; *) log "$hop: not started (user)"; exit 0 ;; esac
  fi
  log "=== hop $hop"
  step "$hop" resolve do_resolve "$hop" "$tm"
  v=$(state_detail "$hop" resolve)
  step "$hop" gates do_gates "$hop" "$tm"
  step all vm-snapshot do_vm_snapshots
  step "$hop" etcd-snapshot do_etcd_snapshot "$hop"
  step "$hop" stage do_stage "$hop" "$v"
  local n d=0
  hop_drains "$hop" && d=1
  [ "$d" = 1 ] && log "$hop: every node will be drained (containerd $(state_detail "$hop" stage | sed "s/ / -> /"); servers too: they run CoreDNS, local-path-provisioner and metrics-server)"
  for n in $(servers); do upgrade_node "$hop" "$v" "$n" "$d"; done
  for n in $(workers); do upgrade_node "$hop" "$v" "$n" "$d"; done
  CUR_KEY=$hop
  step "$hop" verify do_verify "$hop" "$v"
  step "$hop" cleanup do_cleanup "$hop" "$v"
  log "=== hop $hop done: cluster on $v"
  return 0
}

# ---------------------------------------------------------------- main
need kubectl; need ssh; need python3; need awk; need sort; need curl

if [ -n "$RESET" ]; then
  [ -f "$STATE" ] && { awk -F'\t' -v h="$RESET" '$2!=h && index($2, h"/")!=1' "$STATE" > "$STATE.tmp"; mv "$STATE.tmp" "$STATE"; }
  echo "Cleared recorded progress for $RESET in $STATE"; exit 0
fi

kubectl get nodes >/dev/null 2>&1 || { echo "kubectl (context $KUBE_CONTEXT) cannot reach the cluster" >&2; exit 1; }

if [ "$PLAN" = 1 ]; then describe; exit 0; fi

if ! mkdir "$LOCK" 2>/dev/null; then
  echo "Another run holds $LOCK (pid $(cat "$LOCK/pid" 2>/dev/null || echo '?')). If it is not running, remove $LOCK." >&2
  exit 1
fi
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT
trap 'log "interrupted"; [ -n "$CUR_KEY" ] && [ -n "$CUR_PHASE" ] && state_set "$CUR_KEY" "$CUR_PHASE" interrupted; exit 130' INT TERM

log "start: target 1.$TARGET_MINOR, up to $HOPS hop(s), drain=$DRAIN"
i=0
while [ "$i" -lt "$HOPS" ]; do
  [ "$i" -gt 0 ] && { log "settling ${HOP_SETTLE}s before the next hop"; sleep "$HOP_SETTLE"; }
  run_hop || break
  i=$((i + 1))
done
log "stopped after $i hop(s). Next: $0 --plan"
