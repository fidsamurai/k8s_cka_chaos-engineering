#!/usr/bin/env bash
set -euo pipefail

REMOTE="ubuntu@cplane1"
TIMER_FILE="/tmp/cka-sim-4.start"
CAP_MIN=45
SSHKEY="/home/fid/.ssh/fidCplane.pem"

run_remote() {
  ssh -i $SSHKEY -o BatchMode=yes -o ConnectTimeout=5 $REMOTE "$@"
}

print_tasks() {
  cat <<'EOF'
================ CKA DRILL #4 (45m CAP — UNSEEN SUITE) ================

TASK 1 — Namespace: sim4-init (InitContainer + emptyDir + Service)
  1. Create Pod `web-init` (label `app=web-init`) in namespace `sim4-init`:
     - Volume `html-vol` of type `emptyDir`.
     - initContainer `gen-html` (image `busybox`) that runs:
         sh -c "echo sim4-init-ok > /work-dir/index.html"
       mounting `html-vol` at `/work-dir`.
     - Main container `nginx` (image `nginx:1.25-alpine`, containerPort 80)
       mounting `html-vol` at `/usr/share/nginx/html` as readOnly.
  2. Expose `web-init` with ClusterIP Service `web-init-svc` on port 80 -> 80.

TASK 2 — Namespace: sim4-probe (Troubleshoot Probe + Service)
  1. Deployment `checkout` and Service `checkout-svc` are broken.
  2. Fix `checkout` so its `readinessProbe` checks HTTP GET `/` on port 80
     (keep the readinessProbe; do NOT delete it) and 2/2 pods are Ready.
  3. Fix `checkout-svc` so port 80 routes to `checkout` pods (HTTP 200).

TASK 3 — Namespace: sim4-netpol (Cross-Namespace NetworkPolicy AND Logic)
  1. Inspect pods/labels in namespaces `sim4-netpol`, `sim4-client`, `sim4-other`.
  2. In `sim4-netpol`, create NetworkPolicy `allow-client-to-db` targeting
     pods labeled `tier=db` (Ingress only).
  3. Allow TCP port 80 ONLY from pods labeled `role=app` inside namespaces
     labeled `access=granted` (both conditions must match simultaneously).
     - `sim4-client/good-client` -> `db-svc.sim4-netpol` MUST succeed.
     - `sim4-client/bad-client`  -> `db-svc.sim4-netpol` MUST fail.
     - `sim4-other/wrong-ns-client` -> `db-svc.sim4-netpol` MUST fail.

TASK 4 — Namespace: sim4-ops (DaemonSet on Control Plane + Node Export)
  1. In `sim4-ops`, create DaemonSet `node-monitor` (label `app=node-monitor`,
     image `busybox`, command `["sleep", "3600"]`).
  2. Add a toleration so it runs on ALL nodes, including `cplane1`.
  3. On `cplane1`, write all node names sorted alphabetically by metadata.name
     (one name per line, no header) to `/home/ubuntu/sim4-nodes.txt`.

=======================================================================
EOF
}

setup() {
  echo "Setting up CKA Drill #4 on $REMOTE ..."
  run_remote "cat > /tmp/sim4-run.sh; bash /tmp/sim4-run.sh </dev/null; rm -f /tmp/sim4-run.sh" <<'REMOTE_EOF'
set -euo pipefail
for ns in sim4-init sim4-probe sim4-netpol sim4-client sim4-other sim4-ops; do
  kubectl delete ns "$ns" --ignore-not-found --wait=true >/dev/null
done
rm -f /home/ubuntu/sim4-nodes.txt

kubectl create ns sim4-init >/dev/null
kubectl create ns sim4-probe >/dev/null
kubectl create ns sim4-netpol >/dev/null
kubectl create ns sim4-client >/dev/null
kubectl label ns sim4-client access=granted --overwrite >/dev/null
kubectl create ns sim4-other >/dev/null
kubectl create ns sim4-ops >/dev/null

kubectl apply -f - >/dev/null <<'YAML'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: checkout
  namespace: sim4-probe
spec:
  replicas: 2
  selector:
    matchLabels:
      app: checkout
  template:
    metadata:
      labels:
        app: checkout
    spec:
      containers:
      - name: web
        image: nginx:1.25-alpine
        ports:
        - containerPort: 80
        readinessProbe:
          httpGet:
            path: /healthz
            port: 8080
          initialDelaySeconds: 2
          periodSeconds: 3
---
apiVersion: v1
kind: Service
metadata:
  name: checkout-svc
  namespace: sim4-probe
spec:
  selector:
    app: checkout-wrong
  ports:
  - port: 80
    targetPort: 8080
---
apiVersion: v1
kind: Pod
metadata:
  name: db
  namespace: sim4-netpol
  labels:
    tier: db
spec:
  containers:
  - name: db
    image: nginx:1.25-alpine
    ports:
    - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: db-svc
  namespace: sim4-netpol
spec:
  selector:
    tier: db
  ports:
  - port: 80
    targetPort: 80
---
apiVersion: v1
kind: Pod
metadata:
  name: good-client
  namespace: sim4-client
  labels:
    role: app
spec:
  containers:
  - name: c
    image: busybox
    command: ["sleep", "3600"]
---
apiVersion: v1
kind: Pod
metadata:
  name: bad-client
  namespace: sim4-client
  labels:
    role: other
spec:
  containers:
  - name: c
    image: busybox
    command: ["sleep", "3600"]
---
apiVersion: v1
kind: Pod
metadata:
  name: wrong-ns-client
  namespace: sim4-other
  labels:
    role: app
spec:
  containers:
  - name: c
    image: busybox
    command: ["sleep", "3600"]
YAML

kubectl wait --for=condition=Ready pod/db -n sim4-netpol --timeout=60s >/dev/null
kubectl wait --for=condition=Ready pod/good-client pod/bad-client -n sim4-client --timeout=60s >/dev/null
kubectl wait --for=condition=Ready pod/wrong-ns-client -n sim4-other --timeout=60s >/dev/null
REMOTE_EOF

  date +%s > "$TIMER_FILE"
  echo "Setup complete. Timer started."
  print_tasks
}

grade() {
  local elapsed_str="unknown"
  if [[ -f "$TIMER_FILE" ]]; then
    local start_ts now_ts elapsed_min
    start_ts=$(cat "$TIMER_FILE")
    now_ts=$(date +%s)
    elapsed_min=$(( (now_ts - start_ts + 30) / 60 ))
    elapsed_str="${elapsed_min}m / ${CAP_MIN}m cap"
  fi

  echo "=== GRADING CKA DRILL #4 ==="
  echo "Elapsed: $elapsed_str"

  run_remote "cat > /tmp/sim4-run.sh; bash /tmp/sim4-run.sh </dev/null; rm -f /tmp/sim4-run.sh" <<'REMOTE_EOF'
PASS=0
TOTAL=13

ok()   { echo "  [PASS] $1"; PASS=$((PASS + 1)); }
fail() { echo "  [FAIL] $1"; }

echo "--- Task 1: sim4-init ---"
INIT_RC=$(kubectl get pod web-init -n sim4-init -o jsonpath='{.status.initContainerStatuses[?(@.name=="gen-html")].state.terminated.exitCode}' 2>/dev/null || true)
PHASE=$(kubectl get pod web-init -n sim4-init -o jsonpath='{.status.phase}' 2>/dev/null || true)
if [[ "$INIT_RC" == "0" && "$PHASE" == "Running" ]]; then
  ok "web-init Running with gen-html initContainer exit=0"
else
  fail "web-init state invalid (phase='$PHASE', initExit='$INIT_RC')"
fi

RO=$(kubectl get pod web-init -n sim4-init -o jsonpath='{.spec.containers[0].volumeMounts[?(@.mountPath=="/usr/share/nginx/html")].readOnly}' 2>/dev/null || true)
if [[ "$RO" == "true" ]]; then
  ok "nginx mounts /usr/share/nginx/html readOnly"
else
  fail "nginx /usr/share/nginx/html readOnly='$RO' (want true)"
fi

BODY=$(kubectl run sim4-t1-probe -n sim4-init --rm -i --restart=Never --image=busybox -- wget -T 3 -qO- http://web-init-svc 2>/dev/null || true)
if echo "$BODY" | grep -q "sim4-init-ok"; then
  ok "web-init-svc serves 'sim4-init-ok'"
else
  fail "web-init-svc did not serve 'sim4-init-ok'"
fi

echo "--- Task 2: sim4-probe ---"
P_PATH=$(kubectl get deploy checkout -n sim4-probe -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet.path}' 2>/dev/null || true)
P_PORT=$(kubectl get deploy checkout -n sim4-probe -o jsonpath='{.spec.template.spec.containers[0].readinessProbe.httpGet.port}' 2>/dev/null || true)
if [[ "$P_PATH" == "/" && "$P_PORT" == "80" ]]; then
  ok "checkout readinessProbe httpGet / on port 80 kept"
else
  fail "checkout readinessProbe path='$P_PATH' port='$P_PORT' (want '/' and '80')"
fi

READY=$(kubectl get deploy checkout -n sim4-probe -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
if [[ "$READY" == "2" ]]; then
  ok "checkout 2/2 Ready"
else
  fail "checkout readyReplicas='$READY' (want 2)"
fi

HTTP200=$(kubectl run sim4-t2-probe -n sim4-probe --rm -i --restart=Never --image=busybox -- wget -T 3 -S --spider http://checkout-svc 2>&1 || true)
if echo "$HTTP200" | grep -q "200 OK"; then
  ok "checkout-svc routes to checkout (HTTP 200)"
else
  fail "checkout-svc failed HTTP 200 check"
fi

echo "--- Task 3: sim4-netpol ---"
if kubectl get netpol allow-client-to-db -n sim4-netpol >/dev/null 2>&1; then
  ok "NetworkPolicy allow-client-to-db exists"
else
  fail "NetworkPolicy allow-client-to-db missing"
fi

if kubectl exec -n sim4-client good-client -- wget -T 3 -qO- http://db-svc.sim4-netpol.svc.cluster.local >/dev/null 2>&1; then
  ok "sim4-client/good-client -> db-svc allowed"
else
  fail "sim4-client/good-client -> db-svc blocked"
fi

if ! kubectl exec -n sim4-client bad-client -- wget -T 2 -qO- http://db-svc.sim4-netpol.svc.cluster.local >/dev/null 2>&1; then
  ok "sim4-client/bad-client -> db-svc blocked"
else
  fail "sim4-client/bad-client -> db-svc was NOT blocked"
fi

if ! kubectl exec -n sim4-other wrong-ns-client -- wget -T 2 -qO- http://db-svc.sim4-netpol.svc.cluster.local >/dev/null 2>&1; then
  ok "sim4-other/wrong-ns-client -> db-svc blocked"
else
  fail "sim4-other/wrong-ns-client -> db-svc was NOT blocked"
fi

echo "--- Task 4: sim4-ops ---"
TOTAL_NODES=$(kubectl get nodes --no-headers | wc -l | tr -d ' ')
DS_READY=$(kubectl get ds node-monitor -n sim4-ops -o jsonpath='{.status.numberReady}' 2>/dev/null || true)
if [[ "$DS_READY" == "$TOTAL_NODES" && "$TOTAL_NODES" -ge 1 ]]; then
  ok "DaemonSet node-monitor Ready on all $TOTAL_NODES/$TOTAL_NODES nodes"
else
  fail "DaemonSet node-monitor Ready='$DS_READY' (want $TOTAL_NODES)"
fi

CP_POD=$(kubectl get pods -n sim4-ops -l app=node-monitor --field-selector spec.nodeName=cplane1,status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' ')
if [[ "$CP_POD" -ge 1 ]]; then
  ok "node-monitor Running on cplane1"
else
  fail "node-monitor not Running on cplane1"
fi

EXPECTED_NODES=$(kubectl get nodes --sort-by=.metadata.name -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
ACTUAL_NODES=$(cat /home/ubuntu/sim4-nodes.txt 2>/dev/null || true)
if [[ -n "$ACTUAL_NODES" && "$ACTUAL_NODES" == "$EXPECTED_NODES" ]]; then
  ok "/home/ubuntu/sim4-nodes.txt exact sorted node list"
else
  fail "/home/ubuntu/sim4-nodes.txt missing or mismatch"
fi

echo "================================="
echo "SCORE: $PASS / $TOTAL checks passed"
REMOTE_EOF
}

clean() {
  echo "Cleaning CKA Drill #4 on $REMOTE ..."
  run_remote "cat > /tmp/sim4-run.sh; bash /tmp/sim4-run.sh </dev/null; rm -f /tmp/sim4-run.sh" <<'REMOTE_EOF'
for ns in sim4-init sim4-probe sim4-netpol sim4-client sim4-other sim4-ops; do
  kubectl delete ns "$ns" --ignore-not-found --wait=false >/dev/null
done
rm -f /home/ubuntu/sim4-nodes.txt
REMOTE_EOF
  rm -f "$TIMER_FILE"
  echo "Clean complete."
}

case "${1:-}" in
  setup) setup ;;
  tasks) print_tasks ;;
  grade) grade ;;
  clean) clean ;;
  *) echo "Usage: $0 {setup|tasks|grade|clean}"; exit 1 ;;
esac
