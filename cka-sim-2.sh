#!/usr/bin/env bash
set -uo pipefail
TIMER_FILE="/tmp/.cka-drill-2.start"
CAP_MIN=45
PASS=0
FAIL=0

ok()   { echo "  [PASS] $1"; PASS=$((PASS+1)); }
fail() { echo "  [FAIL] $1"; FAIL=$((FAIL+1)); }

show_tasks() {
cat <<'EOF'
=== CKA TIMED DRILL #2 (45-min cap | 4 Tasks) ===
T1 (12m) [drill2-fix] (Broken baseline pre-deployed by setup):
  - Fix Deployment api-broken so 2/2 pods run nginx:1.25-alpine on port 80
  - Fix Service api-svc so ClusterIP port 80 routes cleanly to api-broken pods (HTTP 200)
T2 (10m) [drill2-sidecar]:
  - Pod log-agent in drill2-sidecar with shared emptyDir volume at /var/log:
    * Container app (busybox:1.36): writes "drill2-log-ok" every 5s to /var/log/app.log
    * Container sidecar (busybox:1.36): runs tail -f /var/log/app.log (stdout must emit drill2-log-ok)
T3 (12m) [drill2-config]:
  - ConfigMap app-cfg with APP_ENV=prod
  - Secret app-sec (generic) with API_KEY=s3cr3t-cka
  - Pod cfg-pod (busybox:1.36, sleep 3600) exposing APP_ENV as env var from app-cfg
    AND mounting app-sec read-only at /etc/secret
T4 (11m) [drill2-cron]:
  - CronJob health-ping: schedule "*/5 * * * *", successfulJobsHistoryLimit=2, failedJobsHistoryLimit=1,
    busybox:1.36 printing "ping-ok"
  - Manually create Job health-ping-now from CronJob health-ping and verify it completes with "ping-ok"
EOF
}

cmd_setup() {
  kubectl create ns drill2-fix --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  cat <<'YAML' | kubectl apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api-broken
  namespace: drill2-fix
spec:
  replicas: 2
  selector:
    matchLabels:
      app: api-broken
  template:
    metadata:
      labels:
        app: api-broken
    spec:
      containers:
      - name: web
        image: nginx:1.25-typo
        ports:
        - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: api-svc
  namespace: drill2-fix
spec:
  selector:
    app: api-wrong-label
  ports:
  - port: 80
    targetPort: 8080
YAML
  date +%s > "$TIMER_FILE"
  show_tasks
  echo ""
  echo "Broken baseline injected in drill2-fix. Timer started at $(date '+%H:%M:%S')."
}

cmd_grade() {
  echo "=== GRADING CKA DRILL #2 ==="
  if [[ -f "$TIMER_FILE" ]]; then
    ELAPSED=$(( ($(date +%s) - $(cat "$TIMER_FILE")) / 60 ))
    echo "Elapsed: ${ELAPSED}m / ${CAP_MIN}m cap"
  else
    echo "Elapsed: unknown"
  fi

  echo "--- Task 1: drill2-fix ---"
  IMG=$(kubectl -n drill2-fix get deploy api-broken -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null)
  READY=$(kubectl -n drill2-fix get deploy api-broken -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  [[ "$IMG" == "nginx:1.25-alpine" && "$READY" == "2" ]] \
    && ok "api-broken 2/2 Running on nginx:1.25-alpine" || fail "img='$IMG' ready='$READY'"
  SVC_IP=$(kubectl -n drill2-fix get svc api-svc -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
  [[ -n "$SVC_IP" ]] && curl -sf --max-time 3 "http://${SVC_IP}" | grep -qi "Welcome to nginx" \
    && ok "api-svc routes to api-broken (HTTP 200)" || fail "api-svc unreachable"

  echo "--- Task 2: drill2-sidecar ---"
  PHASE=$(kubectl -n drill2-sidecar get po log-agent -o jsonpath='{.status.phase}' 2>/dev/null)
  [[ "$PHASE" == "Running" ]] && ok "log-agent Running" || fail "log-agent phase='$PHASE'"
  kubectl -n drill2-sidecar logs log-agent -c sidecar --tail=20 2>/dev/null | grep -q "drill2-log-ok" \
    && ok "sidecar logs contain drill2-log-ok" || fail "sidecar logs missing drill2-log-ok"

  echo "--- Task 3: drill2-config ---"
  ENV_VAL=$(kubectl -n drill2-config exec cfg-pod -- printenv APP_ENV 2>/dev/null | tr -d '\r\n')
  [[ "$ENV_VAL" == "prod" ]] && ok "cfg-pod APP_ENV=prod" || fail "APP_ENV='$ENV_VAL'"
  SEC_VAL=$(kubectl -n drill2-config exec cfg-pod -- cat /etc/secret/API_KEY 2>/dev/null | tr -d '\r\n')
  [[ "$SEC_VAL" == "s3cr3t-cka" ]] && ok "/etc/secret/API_KEY matches" || fail "API_KEY='$SEC_VAL'"
  RO=$(kubectl -n drill2-config get po cfg-pod -o jsonpath='{.spec.containers[0].volumeMounts[?(@.mountPath=="/etc/secret")].readOnly}' 2>/dev/null)
  [[ "$RO" == "true" ]] && ok "/etc/secret mounted readOnly" || fail "readOnly='$RO' (want true)"

  echo "--- Task 4: drill2-cron ---"
  SCHED=$(kubectl -n drill2-cron get cj health-ping -o jsonpath='{.spec.schedule}' 2>/dev/null)
  SUCC=$(kubectl -n drill2-cron get cj health-ping -o jsonpath='{.spec.successfulJobsHistoryLimit}' 2>/dev/null)
  FAIL_L=$(kubectl -n drill2-cron get cj health-ping -o jsonpath='{.spec.failedJobsHistoryLimit}' 2>/dev/null)
  [[ "$SCHED" == "*/5 * * * *" && "$SUCC" == "2" && "$FAIL_L" == "1" ]] \
    && ok "CronJob health-ping spec exact" || fail "sched='$SCHED' succ='$SUCC' fail='$FAIL_L'"
  JSUCC=$(kubectl -n drill2-cron get job health-ping-now -o jsonpath='{.status.succeeded}' 2>/dev/null)
  [[ "$JSUCC" == "1" ]] && ok "Job health-ping-now succeeded" || fail "Job succeeded='$JSUCC'"
  kubectl -n drill2-cron logs job/health-ping-now 2>/dev/null | grep -q "ping-ok" \
    && ok "Job logs contain ping-ok" || fail "Job logs missing ping-ok"

  echo "================================="
  echo "SCORE: ${PASS} / $((PASS+FAIL)) checks passed"
}

cmd_clean() {
  kubectl delete ns drill2-fix drill2-sidecar drill2-config drill2-cron --ignore-not-found --wait=false
  rm -f "$TIMER_FILE"
  echo "Cleaned Drill #2 objects."
}

case "${1:-}" in
  setup) cmd_setup ;;
  tasks) show_tasks ;;
  grade) cmd_grade ;;
  clean) cmd_clean ;;
  *) echo "Usage: $0 {setup|tasks|grade|clean}" ; exit 1 ;;
esac