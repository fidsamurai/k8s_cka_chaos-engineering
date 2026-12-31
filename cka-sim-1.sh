#!/usr/bin/env bash
set -uo pipefail
TIMER_FILE="/tmp/.cka-drill-1.start"
CAP_MIN=45
PASS=0
FAIL=0

ok()   { echo "  [PASS] $1"; PASS=$((PASS+1)); }
fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

show_tasks() {
cat <<'EOF'
=== CKA TIMED DRILL #1 (45-min cap | 4 Tasks) ===
T1 (10m) [drill1-rollout]:
  - Taint worker1: env=prod:NoSchedule
  - Deployment web-app (2 replicas, container nginx, nginx:1.25-alpine, port 80),
    tolerate env=prod:NoSchedule, nodeAffinity on kubernetes.io/hostname=worker1
  - ClusterIP Service web-svc on port 80
  - Upgrade to nginx:1.26-alpine -> nginx:bad-tag (verify stall) -> kubectl rollout undo back to nginx:1.26-alpine
T2 (10m) [drill1-rbac]:
  - SA pod-auditor, Role pod-reader (get,list,watch on pods & pods/log), RoleBinding pod-auditor-binding
T3 (15m) [drill1-netpol]:
  - Pods on worker-2: db (nginx:1.25-alpine, role=db, port 80), api (busybox:1.36, role=api), rogue (busybox:1.36, role=rogue)
  - ClusterIP Service db-svc:80 -> role=db
  - NetworkPolicy allow-api-to-db: Ingress TCP 80 to role=db ONLY from role=api in drill1-netpol (no namespaceSelector)
T4 (10m) [drill1-storage]:
  - PV drill1-pv: 100Mi, RWO, Retain, storageClassName=manual, hostPath=/mnt/drill1-data, nodeAffinity kubernetes.io/hostname=worker-2
  - PVC drill1-pvc: 50Mi, RWO, storageClassName=manual (Bound to drill1-pv)
  - writer-pod (busybox:1.36) mounts /data, writes "cka-drill1-ok" to /data/status.txt, then DELETE writer-pod
  - reader-pod (busybox:1.36) mounts /data and stays Running with /data/status.txt = "cka-drill1-ok"
EOF
}

cmd_setup() {
  date +%s > "$TIMER_FILE"
  show_tasks
  echo ""
  echo "Timer started at $(date '+%H:%M:%S'). Run './cka-drill-1.sh grade' at or before +${CAP_MIN}m."
}

cmd_grade() {
  echo "=== GRADING CKA DRILL #1 ==="
  if [[ -f "$TIMER_FILE" ]]; then
    ELAPSED=$(( ($(date +%s) - $(cat "$TIMER_FILE")) / 60 ))
    echo "Elapsed: ${ELAPSED}m / ${CAP_MIN}m cap"
  else
    echo "Elapsed: unknown (run setup first to track time)"
  fi

  echo "--- Task 1: drill1-rollout ---"
  kubectl get no worker1 -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect}{"\n"}{end}' 2>/dev/null | grep -qx 'env=prod:NoSchedule' \
    && ok "worker1 taint env=prod:NoSchedule" || fail "worker1 taint missing or wrong"
  IMG=$(kubectl -n drill1-rollout get deploy web-app -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)
  [[ "$IMG" == "nginx:1.26-alpine" ]] && ok "web-app image nginx:1.26-alpine" || fail "web-app image='$IMG' (want nginx:1.26-alpine)"
  PORT=$(kubectl -n drill1-rollout get deploy web-app -o jsonpath='{.spec.template.spec.containers[0].ports[0].containerPort}' 2>/dev/null)
  [[ "$PORT" == "80" ]] && ok "containerPort 80 set" || fail "containerPort='$PORT' (want 80)"
  AFF=$(kubectl -n drill1-rollout get deploy web-app -o jsonpath='{.spec.template.spec.affinity.nodeAffinity}' 2>/dev/null)
  echo "$AFF" | grep -q 'kubernetes.io/hostname' && echo "$AFF" | grep -q 'worker1' \
    && ok "nodeAffinity pins worker1" || fail "nodeAffinity missing kubernetes.io/hostname=worker1"
  READY=$(kubectl -n drill1-rollout get deploy web-app -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  NODES=$(kubectl -n drill1-rollout get po --field-selector=status.phase=Running -o jsonpath='{.items[*].spec.nodeName}' 2>/dev/null)
  [[ "$READY" == "2" && "$NODES" == "worker1 worker1" ]] \
    && ok "2/2 pods Running on worker1" || fail "ready='$READY' nodes='$NODES'"
  REV=$(kubectl -n drill1-rollout get deploy web-app -o jsonpath='{.metadata.annotations.deployment\.kubernetes\.io/revision}' 2>/dev/null)
  [[ -n "$REV" && "$REV" -ge 4 ]] && ok "rollout history rev=$REV (>=4, undo used)" || fail "revision='$REV' (want >=4)"
  SVC_IP=$(kubectl -n drill1-rollout get svc web-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
  [[ -n "$SVC_IP" ]] && curl -sf --max-time 3 "http://${SVC_IP}" | grep -qi "Welcome to nginx" \
    && ok "web-svc HTTP 200 live" || fail "web-svc unreachable or missing"

  echo "--- Task 2: drill1-rbac ---"
  kubectl -n drill1-rbac get sa pod-auditor &>/dev/null && ok "SA pod-auditor exists" || fail "SA pod-auditor missing"
  kubectl -n drill1-rbac get role pod-reader &>/dev/null && ok "Role pod-reader exists" || fail "Role pod-reader missing"
  kubectl -n drill1-rbac get rolebinding pod-auditor-binding &>/dev/null && ok "RoleBinding pod-auditor-binding exists" || fail "RoleBinding missing"
  SA="system:serviceaccount:drill1-rbac:pod-auditor"
  [[ "$(kubectl auth can-i get pods --as=$SA -n drill1-rbac 2>/dev/null)" == "yes" ]] \
    && [[ "$(kubectl auth can-i list pods --as=$SA -n drill1-rbac 2>/dev/null)" == "yes" ]] \
    && [[ "$(kubectl auth can-i watch pods --as=$SA -n drill1-rbac 2>/dev/null)" == "yes" ]] \
    && [[ "$(kubectl auth can-i get pods/log --as=$SA -n drill1-rbac 2>/dev/null)" == "yes" ]] \
    && ok "positive RBAC (get/list/watch pods + pods/log)" || fail "missing positive RBAC permissions"
  [[ "$(kubectl auth can-i delete pods --as=$SA -n drill1-rbac 2>/dev/null)" == "no" ]] \
    && [[ "$(kubectl auth can-i list pods --as=$SA -n kube-system 2>/dev/null)" == "no" ]] \
    && ok "negative RBAC enforced" || fail "excessive RBAC permissions"

  echo "--- Task 3: drill1-netpol ---"
  NP_YAML=$(kubectl -n drill1-netpol get netpol allow-api-to-db -o yaml 2>/dev/null)
  if [[ -n "$NP_YAML" ]]; then
    echo "$NP_YAML" | grep -q 'namespaceSelector:' \
      && fail "allow-api-to-db has stray namespaceSelector" \
      || ok "allow-api-to-db clean (no namespaceSelector)"
  else
    fail "NetworkPolicy allow-api-to-db missing"
  fi
  kubectl -n drill1-netpol exec api -- wget -T 3 -qO- http://db-svc 2>/dev/null | grep -qi "Welcome to nginx" \
    && ok "api -> db-svc allowed" || fail "api -> db-svc failed"
  if kubectl -n drill1-netpol exec rogue -- wget -T 3 -qO- http://db-svc &>/dev/null; then
    fail "rogue -> db-svc was NOT blocked"
  else
    ok "rogue -> db-svc blocked"
  fi

  echo "--- Task 4: drill1-storage ---"
  PV_PHASE=$(kubectl get pv drill1-pv -o jsonpath='{.status.phase}' 2>/dev/null)
  PV_RECLAIM=$(kubectl get pv drill1-pv -o jsonpath='{.spec.persistentVolumeReclaimPolicy}' 2>/dev/null)
  PV_AFF=$(kubectl get pv drill1-pv -o jsonpath='{.spec.nodeAffinity}' 2>/dev/null)
  [[ "$PV_PHASE" == "Bound" && "$PV_RECLAIM" == "Retain" ]] && echo "$PV_AFF" | grep -q 'worker-2' \
    && ok "PV drill1-pv Bound + Retain + worker-2 affinity" || fail "PV phase='$PV_PHASE' reclaim='$PV_RECLAIM'"
  PVC_VOL=$(kubectl -n drill1-storage get pvc drill1-pvc -o jsonpath='{.spec.volumeName}' 2>/dev/null)
  [[ "$PVC_VOL" == "drill1-pv" ]] && ok "PVC drill1-pvc bound to drill1-pv" || fail "PVC volume='$PVC_VOL'"
  kubectl -n drill1-storage get po writer-pod &>/dev/null \
    && fail "writer-pod still exists (delete it)" || ok "writer-pod deleted"
  DATA=$(kubectl -n drill1-storage exec reader-pod -- cat /data/status.txt 2>/dev/null | tr -d '\r\n')
  [[ "$DATA" == "cka-drill1-ok" ]] && ok "reader-pod persisted 'cka-drill1-ok'" || fail "reader-pod data='$DATA'"

  echo "================================="
  echo "SCORE: ${PASS} / $((PASS+FAIL)) checks passed"
}

cmd_clean() {
  kubectl delete ns drill1-rollout drill1-rbac drill1-netpol drill1-storage --ignore-not-found --wait=false
  kubectl delete pv drill1-pv --ignore-not-found
  kubectl taint no worker1 env=prod:NoSchedule- 2>/dev/null || true
  rm -f "$TIMER_FILE"
  echo "Cleaned Drill #1 objects."
}

case "${1:-}" in
  setup) cmd_setup ;;
  tasks) show_tasks ;;
  grade) cmd_grade ;;
  clean) cmd_clean ;;
  *) echo "Usage: $0 {setup|tasks|grade|clean}" ; exit 1 ;;
esac