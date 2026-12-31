#!/usr/bin/env bash
set -uo pipefail
TIMER_FILE="/tmp/.cka-drill-3.start"
CAP_MIN=45
PASS=0
FAIL=0

ok()   { echo "  [PASS] $1"; PASS=$((PASS+1)); }
fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

show_tasks() {
cat <<'EOF'
=== CKA TIMED DRILL #3 (45-min cap | 4 Tasks) ===
T1 (12m) [drill3-netfix] (Broken baseline pre-deployed by setup):
  - Pods fe (role=fe), be (role=be, nginx:1.25-alpine on port 80), rogue (role=rogue), and Service be-svc exist.
  - NetworkPolicy restrict-be currently blocks fe because of a wrong podSelector label and port.
  - Fix restrict-be WITHOUT deleting it so fe reaches be-svc:80 while rogue stays blocked.
T2 (10m) [drill3-crbac]:
  - SA node-viewer in drill3-crbac
  - ClusterRole pv-node-reader: get,list on nodes and persistentvolumes
  - ClusterRoleBinding node-viewer-binding binding pv-node-reader to node-viewer
T3 (12m) [drill3-limits]:
  - Namespace drill3-limits with ResourceQuota ns-quota: pods=4, requests.cpu=500m, requests.memory=256Mi
  - Deployment limited-app (2 replicas, nginx:1.25-alpine, requests cpu=100m/mem=64Mi, limits cpu=200m/mem=128Mi)
T4 (11m) [drill3-drain]:
  - Cordon worker1 so new pods cannot schedule on it
  - Deploy pinned-w2 (2 replicas, nginx:1.25-alpine) in drill3-drain and confirm BOTH pods land on worker-2
  - Uncordon worker1 back to schedulable while keeping pinned-w2 running on worker-2
EOF
}

cmd_setup() {
  kubectl create ns drill3-netfix --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  cat <<'YAML' | kubectl apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: be
  namespace: drill3-netfix
  labels:
    role: be
spec:
  containers:
  - name: nginx
    image: nginx:1.25-alpine
    ports:
    - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: be-svc
  namespace: drill3-netfix
spec:
  selector:
    role: be
  ports:
  - port: 80
    targetPort: 80
---
apiVersion: v1
kind: Pod
metadata:
  name: fe
  namespace: drill3-netfix
  labels:
    role: fe
spec:
  containers:
  - name: c
    image: busybox:1.36
    command: ["sleep", "3600"]
---
apiVersion: v1
kind: Pod
metadata:
  name: rogue
  namespace: drill3-netfix
  labels:
    role: rogue
spec:
  containers:
  - name: c
    image: busybox:1.36
    command: ["sleep", "3600"]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: restrict-be
  namespace: drill3-netfix
spec:
  podSelector:
    matchLabels:
      role: be
  policyTypes:
  - Ingress
  ingress:
  - from:
    - podSelector:
        matchLabels:
          role: frontend-wrong
    ports:
    - protocol: TCP
      port: 8080
YAML
  date +%s > "$TIMER_FILE"
  show_tasks
  echo ""
  echo "Broken baseline injected in drill3-netfix. Timer started at $(date '+%H:%M:%S')."
}

cmd_grade() {
  echo "=== GRADING CKA DRILL #3 ==="
  if [[ -f "$TIMER_FILE" ]]; then
    ELAPSED=$(( ($(date +%s) - $(cat "$TIMER_FILE")) / 60 ))
    echo "Elapsed: ${ELAPSED}m / ${CAP_MIN}m cap"
  else
    echo "Elapsed: unknown"
  fi

  echo "--- Task 1: drill3-netfix ---"
  kubectl -n drill3-netfix get netpol restrict-be &>/dev/null \
    && ok "NetworkPolicy restrict-be kept in place" || fail "restrict-be deleted or missing"
  kubectl -n drill3-netfix exec fe -- wget -T 3 -qO- http://be-svc 2>/dev/null | grep -qi "Welcome to nginx" \
    && ok "fe -> be-svc allowed" || fail "fe -> be-svc failed"
  if kubectl -n drill3-netfix exec rogue -- wget -T 3 -qO- http://be-svc &>/dev/null; then
    fail "rogue -> be-svc was NOT blocked"
  else
    ok "rogue -> be-svc blocked"
  fi

  echo "--- Task 2: drill3-crbac ---"
  kubectl -n drill3-crbac get sa node-viewer &>/dev/null && ok "SA node-viewer exists" || fail "SA missing"
  kubectl get clusterrole pv-node-reader &>/dev/null && ok "ClusterRole pv-node-reader exists" || fail "ClusterRole missing"
  kubectl get clusterrolebinding node-viewer-binding &>/dev/null && ok "ClusterRoleBinding exists" || fail "ClusterRoleBinding missing"
  SA="system:serviceaccount:drill3-crbac:node-viewer"
  [[ "$(kubectl auth can-i list nodes --as=$SA 2>/dev/null)" == "yes" ]] \
    && [[ "$(kubectl auth can-i get persistentvolumes --as=$SA 2>/dev/null)" == "yes" ]] \
    && ok "positive ClusterRBAC (nodes + persistentvolumes)" || fail "missing positive permissions"
  [[ "$(kubectl auth can-i delete nodes --as=$SA 2>/dev/null)" == "no" ]] \
    && [[ "$(kubectl auth can-i list secrets --as=$SA -A 2>/dev/null)" == "no" ]] \
    && ok "negative ClusterRBAC enforced" || fail "excessive ClusterRBAC permissions"

  echo "--- Task 3: drill3-limits ---"
  QPODS=$(kubectl -n drill3-limits get quota ns-quota -o jsonpath='{.spec.hard.pods}' 2>/dev/null)
  QCPU=$(kubectl -n drill3-limits get quota ns-quota -o jsonpath='{.spec.hard.requests\.cpu}' 2>/dev/null)
  QMEM=$(kubectl -n drill3-limits get quota ns-quota -o jsonpath='{.spec.hard.requests\.memory}' 2>/dev/null)
  [[ "$QPODS" == "4" && "$QCPU" == "500m" && "$QMEM" == "256Mi" ]] \
    && ok "ResourceQuota ns-quota exact" || fail "quota pods='$QPODS' cpu='$QCPU' mem='$QMEM'"
  READY=$(kubectl -n drill3-limits get deploy limited-app -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  RCPU=$(kubectl -n drill3-limits get deploy limited-app -o jsonpath='{.spec.template.spec.containers[0].resources.requests.cpu}' 2>/dev/null)
  RMEM=$(kubectl -n drill3-limits get deploy limited-app -o jsonpath='{.spec.template.spec.containers[0].resources.requests.memory}' 2>/dev/null)
  LCPU=$(kubectl -n drill3-limits get deploy limited-app -o jsonpath='{.spec.template.spec.containers[0].resources.limits.cpu}' 2>/dev/null)
  LMEM=$(kubectl -n drill3-limits get deploy limited-app -o jsonpath='{.spec.template.spec.containers[0].resources.limits.memory}' 2>/dev/null)
  [[ "$READY" == "2" && "$RCPU" == "100m" && "$RMEM" == "64Mi" && "$LCPU" == "200m" && "$LMEM" == "128Mi" ]] \
    && ok "limited-app 2/2 Running with exact requests/limits" || fail "ready='$READY' req='${RCPU}/${RMEM}' lim='${LCPU}/${LMEM}'"

  echo "--- Task 4: drill3-drain ---"
  UNSCHED=$(kubectl get no worker1 -o jsonpath='{.spec.unschedulable}' 2>/dev/null)
  [[ -z "$UNSCHED" || "$UNSCHED" == "false" ]] \
    && ok "worker1 uncordoned (schedulable)" || fail "worker1 still cordoned"
  READY=$(kubectl -n drill3-drain get deploy pinned-w2 -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  NODES=$(kubectl -n drill3-drain get po --field-selector=status.phase=Running -o jsonpath='{.items[*].spec.nodeName}' 2>/dev/null)
  [[ "$READY" == "2" && "$NODES" == "worker-2 worker-2" ]] \
    && ok "pinned-w2 2/2 Running on worker-2" || fail "ready='$READY' nodes='$NODES'"

  echo "================================="
  echo "SCORE: ${PASS} / $((PASS+FAIL)) checks passed"
}

cmd_clean() {
  kubectl delete ns drill3-netfix drill3-crbac drill3-limits drill3-drain --ignore-not-found --wait=false
  kubectl delete clusterrole pv-node-reader --ignore-not-found
  kubectl delete clusterrolebinding node-viewer-binding --ignore-not-found
  kubectl uncordon worker1 2>/dev/null || true
  rm -f "$TIMER_FILE"
  echo "Cleaned Drill #3 objects."
}

case "${1:-}" in
  setup) cmd_setup ;;
  tasks) show_tasks ;;
  grade) cmd_grade ;;
  clean) cmd_clean ;;
  *) echo "Usage: $0 {setup|tasks|grade|clean}" ; exit 1 ;;
esac