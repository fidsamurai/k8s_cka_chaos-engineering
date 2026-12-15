#!/usr/bin/env bash
set -euo pipefail

# === Cluster Config (override via env vars if needed) ===
SSH_USER="${SSH_USER:-ubuntu}"
CPLANE_IP="${CPLANE_IP:-192.168.122.11}"
WORKER1_IP="${WORKER1_IP:-192.168.122.21}"
WORKER2_IP="${WORKER2_IP:-192.168.122.22}"
CPLANE_KEY="${CPLANE_KEY:-$HOME/.ssh/fidCplane.pem}"
WORKER_KEY="${WORKER_KEY:-$HOME/.ssh/fidWorker.pem}"
SNAPSHOT_NAME="${SNAPSHOT_NAME:-clean-cluster}"
VMS=("cplane-1" "worker-1" "worker-2")

STATE_DIR="${HOME}/.cka-sim"
STATE_FILE="${STATE_DIR}/active.env"
NS="cka-sim"

SSH_OPTS=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR)

ssh_cp() { ssh "${SSH_OPTS[@]}" -i "$CPLANE_KEY" "${SSH_USER}@${CPLANE_IP}" "$@"; }
ssh_w1() { ssh "${SSH_OPTS[@]}" -i "$WORKER_KEY" "${SSH_USER}@${WORKER1_IP}" "$@"; }

save_state() {
  mkdir -p "$STATE_DIR"
  cat > "$STATE_FILE" <<EOF
SCENARIO_ID="$1"
START_EPOCH="$(date +%s)"
EOF
}

load_state() {
  if [[ ! -f "$STATE_FILE" ]]; then
    echo "No active drill. Run: $0 start"
    exit 1
  fi
  # shellcheck disable=SC1090
  source "$STATE_FILE"
}

elapsed_time() {
  local now diff mins secs
  now="$(date +%s)"
  diff=$(( now - START_EPOCH ))
  mins=$(( diff / 60 ))
  secs=$(( diff % 60 ))
  printf "%dm %02ds" "$mins" "$secs"
}

ensure_clean_ns() {
  ssh_cp "kubectl delete ns ${NS} --ignore-not-found --wait=true >/dev/null 2>&1 || true; kubectl create ns ${NS} >/dev/null"
}

ensure_vms_running() {
  local running_vms missing=()
  running_vms="$(sudo virsh list --state-running --name)"

  for vm in "${VMS[@]}"; do
    if ! grep -qx "$vm" <<< "$running_vms"; then
      missing+=("$vm")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    echo "ERROR: VM(s) not running: ${missing[*]}"
    exit 1
  fi
}

cluster_nodes_ready() {
  local out
  out="$(ssh_cp "kubectl get nodes --no-headers")" || return 1
  awk 'NF==0 { next } { count++ } $2 != "Ready" { exit 1 } END { if (count < 2) exit 1 }' <<< "$out"
}

verify_baseline() {
  echo "Checking KVM VMs..."
  ensure_vms_running

  echo "Checking Kubernetes nodes..."
  if ! cluster_nodes_ready; then
    echo "ERROR: Cluster is not healthy. Run '$0 reset' to revert KVM snapshots first."
    exit 1
  fi
}

# ==============================================================================
# SCENARIO INJECTORS
# ==============================================================================

inject_1() {
  ssh_cp "sudo sed -i 's|--etcd-servers=https://127.0.0.1:2379|--etcd-servers=https://127.0.0.1:2389|' /etc/kubernetes/manifests/kube-apiserver.yaml"
  sleep 4
}

inject_2() {
  ssh_w1 "sudo sed -i 's|:6443|:6444|' /etc/kubernetes/kubelet.conf && sudo systemctl disable kubelet >/dev/null 2>&1 && sudo systemctl restart kubelet"
}

inject_3() {
  ensure_clean_ns
  ssh_cp "sudo sed -i 's|- kube-scheduler|- kube-schedulerr|' /etc/kubernetes/manifests/kube-scheduler.yaml"
  sleep 4
  ssh_cp "kubectl -n ${NS} create deployment web-check --image=nginx:alpine --replicas=1 >/dev/null"
}

inject_4() {
  ensure_clean_ns
  ssh_cp "kubectl -n ${NS} apply -f - >/dev/null" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: api-backend
spec:
  replicas: 1
  selector:
    matchLabels:
      app: api-v2
  template:
    metadata:
      labels:
        app: api-v2
    spec:
      containers:
        - name: nginx
          image: nginx:alpine
          ports:
            - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: api-svc
spec:
  selector:
    app: api-v1
  ports:
    - port: 80
      targetPort: 8080
EOF
}

inject_5() {
  ensure_clean_ns
  ssh_cp "kubectl -n ${NS} apply -f - >/dev/null" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: frontend
  labels:
    role: frontend
spec:
  containers:
    - name: busybox
      image: busybox:1.36
      command: ["sleep", "3600"]
---
apiVersion: v1
kind: Pod
metadata:
  name: intruder
  labels:
    role: intruder
spec:
  containers:
    - name: busybox
      image: busybox:1.36
      command: ["sleep", "3600"]
---
apiVersion: v1
kind: Pod
metadata:
  name: backend
  labels:
    role: backend
spec:
  containers:
    - name: nginx
      image: nginx:alpine
      ports:
        - containerPort: 80
---
apiVersion: v1
kind: Service
metadata:
  name: backend-svc
spec:
  selector:
    role: backend
  ports:
    - port: 80
      targetPort: 80
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: default-deny-all
spec:
  podSelector: {}
  policyTypes:
    - Ingress
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-frontend
spec:
  podSelector:
    matchLabels:
      role: backend
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              role: web
      ports:
        - protocol: TCP
          port: 8080
EOF
}

inject_6() {
  ensure_clean_ns
  ssh_cp "kubectl -n ${NS} apply -f - >/dev/null" <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ops-auditor
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: pod-reader
rules:
  - apiGroups: ["apps"]
    resources: ["pods"]
    verbs: ["get"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ops-auditor-binding
subjects:
  - kind: ServiceAccount
    name: ops-audit
    namespace: cka-sim
roleRef:
  kind: Role
  name: pod-reader
  apiGroup: rbac.authorization.k8s.io
EOF
}

inject_7() {
  ensure_clean_ns
  ssh_cp "kubectl delete pv sim-pv --ignore-not-found >/dev/null 2>&1 || true"
  ssh_cp "kubectl -n ${NS} apply -f - >/dev/null" <<'EOF'
apiVersion: v1
kind: PersistentVolume
metadata:
  name: sim-pv
spec:
  capacity:
    storage: 1Gi
  accessModes:
    - ReadWriteOnce
  storageClassName: manual
  hostPath:
    path: /mnt/sim-data
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: sim-pvc
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: standard
  resources:
    requests:
      storage: 2Gi
---
apiVersion: v1
kind: Pod
metadata:
  name: storage-app
spec:
  containers:
    - name: nginx
      image: nginx:alpine
      volumeMounts:
        - mountPath: /usr/share/nginx/html
          name: data
  volumes:
    - name: data
      persistentVolumeClaim:
        claimName: sim-pvc
EOF
}

inject_8() {
  ensure_clean_ns
  ssh_cp "kubectl cordon worker1 >/dev/null && kubectl taint nodes worker-2 maintenance=true:NoSchedule --overwrite >/dev/null"
  ssh_cp "kubectl -n ${NS} create deployment ha-web --image=nginx:alpine --replicas=2 >/dev/null"
}

# ==============================================================================
# TICKETS (ZERO SPOILERS)
# ==============================================================================

print_ticket() {
  local id="$1"
  echo "============================================================"
  echo "  CKA FLIGHT SIMULATOR — SCENARIO #${id}"
  echo "============================================================"
  case "$id" in
    1)
      cat <<'EOF'
Domain:   Troubleshooting (Control Plane)
Target:   cplane1 (192.168.122.11)
Ticket:   kubectl commands fail on cplane1. Restore the control plane
          so all nodes report Ready and the API server responds cleanly.
EOF
      ;;
    2)
      cat <<'EOF'
Domain:   Troubleshooting (Worker Node)
Target:   worker1 (192.168.122.21)
Ticket:   worker1 is losing contact with the control plane (NotReady).
          Restore worker1 to Ready and ensure kubelet starts on boot.
EOF
      ;;
    3)
      cat <<'EOF'
Domain:   Troubleshooting (Control Plane Scheduling)
Target:   cplane1 / namespace: cka-sim
Ticket:   Deployment 'web-check' in namespace 'cka-sim' is stuck in Pending.
          Fix the cluster issue so 'web-check' reaches 1/1 Ready.
EOF
      ;;
    4)
      cat <<'EOF'
Domain:   Services & Networking
Target:   namespace: cka-sim
Ticket:   Internal requests to http://api-svc.cka-sim.svc.cluster.local:80
          fail. Fix the service routing so traffic reaches 'api-backend'
          without deleting the deployment.
EOF
      ;;
    5)
      cat <<'EOF'
Domain:   NetworkPolicy (Calico)
Target:   namespace: cka-sim
Ticket:   Pod 'frontend' cannot reach 'backend-svc:80'. Keep 'default-deny-all'
          intact. Fix 'allow-frontend' so ONLY pods with label 'role=frontend'
          can reach pods with 'role=backend' on TCP port 80.
EOF
      ;;
    6)
      cat <<'EOF'
Domain:   RBAC & Security
Target:   namespace: cka-sim
Ticket:   ServiceAccount 'ops-auditor' must be able to get, list, and watch
          pods in namespace 'cka-sim'. It must NOT be able to delete pods
          or list secrets. Fix the existing RBAC objects.
EOF
      ;;
    7)
      cat <<'EOF'
Domain:   Storage (PV / PVC)
Target:   namespace: cka-sim
Ticket:   Pod 'storage-app' is stuck in Pending because 'sim-pvc' will not
          bind to 'sim-pv' (1Gi, storageClassName: manual). Fix the binding
          so 'storage-app' reaches Running.
EOF
      ;;
    8)
      cat <<'EOF'
Domain:   Cluster Maintenance & Scheduling
Target:   worker1, worker-2 / namespace: cka-sim
Ticket:   Deployment 'ha-web' in namespace 'cka-sim' cannot schedule its
          2 replicas. Remove node maintenance blocks on both workers so
          'ha-web' runs with 2/2 Ready replicas.
EOF
      ;;
  esac
  echo "------------------------------------------------------------"
  echo "Commands:  $0 check         (grade your fix)"
  echo "           $0 check answer  (grade + show official solution)"
  echo "           $0 hint          (small nudge)"
  echo "           $0 reset         (revert KVM snapshots to ${SNAPSHOT_NAME})"
  echo "============================================================"
}

# ==============================================================================
# HINTS & SOLUTIONS
# ==============================================================================

print_hint() {
  case "$1" in
    1) echo "Hint: Inspect containerd on cplane1 with 'sudo crictl ps -a' and 'sudo crictl logs <id>', then check /etc/kubernetes/manifests/." ;;
    2) echo "Hint: On worker1, run 'systemctl is-enabled kubelet' and 'sudo journalctl -u kubelet -n 30 --no-pager'." ;;
    3) echo "Hint: Check 'kubectl get pods -n kube-system' and inspect /etc/kubernetes/manifests/kube-scheduler.yaml on cplane1." ;;
    4) echo "Hint: Run 'kubectl -n cka-sim get endpoints api-svc' and compare Service selector/targetPort against Deployment labels/containerPort." ;;
    5) echo "Hint: Run 'kubectl -n cka-sim describe netpol allow-frontend' and compare podSelector labels + ports against 'frontend' and 'backend'." ;;
    6) echo "Hint: Check apiGroups/verbs on Role 'pod-reader' and subjects[0].name on RoleBinding 'ops-auditor-binding'." ;;
    7) echo "Hint: Compare 'kubectl get pv sim-pv -o yaml' and 'kubectl -n cka-sim get pvc sim-pvc -o yaml'. Most PVC spec fields are immutable." ;;
    8) echo "Hint: Run 'kubectl get nodes' and 'kubectl describe nodes worker1 worker-2 | grep -E \"Taints|Unschedulable\"'." ;;
  esac
}

print_answer() {
  echo "=== OFFICIAL SOLUTION — SCENARIO #$1 ==="
  case "$1" in
    1)
      cat <<'EOF'
Root Cause:
  /etc/kubernetes/manifests/kube-apiserver.yaml pointed --etcd-servers to port 2389 instead of 2379.

Diagnostics (on cplane1):
  sudo crictl ps -a | grep kube-apiserver
  sudo crictl logs <exited-container-id>

Fix (on cplane1):
  sudo sed -i 's|127.0.0.1:2389|127.0.0.1:2379|' /etc/kubernetes/manifests/kube-apiserver.yaml
  # kubelet auto-restarts static pods within 10-20s
  kubectl get nodes
EOF
      ;;
    2)
      cat <<'EOF'
Root Cause:
  On worker1, /etc/kubernetes/kubelet.conf pointed to port 6444 instead of 6443, and kubelet was disabled.

Diagnostics (on worker1):
  sudo systemctl status kubelet
  sudo journalctl -u kubelet -n 30 --no-pager

Fix (on worker1):
  sudo sed -i 's|:6444|:6443|' /etc/kubernetes/kubelet.conf
  sudo systemctl enable --now kubelet
  sudo systemctl restart kubelet
EOF
      ;;
    3)
      cat <<'EOF'
Root Cause:
  /etc/kubernetes/manifests/kube-scheduler.yaml had a typo ('kube-schedulerr').

Diagnostics (on cplane1):
  kubectl get pods -n kube-system
  kubectl describe pod -n kube-system kube-scheduler-cplane1

Fix (on cplane1):
  sudo sed -i 's|kube-schedulerr|kube-scheduler|' /etc/kubernetes/manifests/kube-scheduler.yaml
  kubectl -n cka-sim get pods -w
EOF
      ;;
    4)
      cat <<'EOF'
Root Cause:
  Service 'api-svc' had selector 'app=api-v1' (pods have 'app=api-v2') and targetPort 8080 (nginx listens on 80).

Diagnostics:
  kubectl -n cka-sim get endpoints api-svc
  kubectl -n cka-sim get pods --show-labels
  kubectl -n cka-sim describe svc api-svc

Fix:
  kubectl -n cka-sim patch svc api-svc -p '{"spec":{"selector":{"app":"api-v2"},"ports":[{"port":80,"targetPort":80}]}}'
EOF
      ;;
    5)
      cat <<'EOF'
Root Cause:
  NetworkPolicy 'allow-frontend' matched podSelector 'role=web' instead of 'role=frontend' and allowed port 8080 instead of 80.

Diagnostics:
  kubectl -n cka-sim get pods --show-labels
  kubectl -n cka-sim describe netpol allow-frontend

Fix:
  kubectl -n cka-sim edit netpol allow-frontend
  # Change role: web -> role: frontend and port: 8080 -> port: 80
EOF
      ;;
    6)
      cat <<'EOF'
Root Cause:
  1. Role 'pod-reader' used apiGroups: ["apps"] instead of [""] (core group for pods) and only had verb ["get"].
  2. RoleBinding 'ops-auditor-binding' referenced 'ops-audit' instead of 'ops-auditor'.

Fix:
  kubectl -n cka-sim patch role pod-reader --type=json \
    -p='[{"op":"replace","path":"/rules/0/apiGroups","value":[""]},{"op":"replace","path":"/rules/0/verbs","value":["get","list","watch"]}]'
  kubectl -n cka-sim patch rolebinding ops-auditor-binding --type=json \
    -p='[{"op":"replace","path":"/subjects/0/name","value":"ops-auditor"}]'
EOF
      ;;
    7)
      cat <<'EOF'
Root Cause:
  PVC 'sim-pvc' requested storageClassName 'standard' and 2Gi, while PV 'sim-pv' offers 'manual' and 1Gi.

Fix:
  # PVC storageClassName and size shrink are immutable — recreate PVC and Pod:
  kubectl -n cka-sim delete pod storage-app --force --grace-period=0
  kubectl -n cka-sim delete pvc sim-pvc
  # Recreate sim-pvc (storageClassName: manual, storage: 1Gi) and storage-app
EOF
      ;;
    8)
      cat <<'EOF'
Root Cause:
  worker1 was cordoned (SchedulingDisabled) and worker-2 had taint 'maintenance=true:NoSchedule'.

Diagnostics:
  kubectl get nodes
  kubectl describe node worker-2 | grep Taints

Fix:
  kubectl uncordon worker1
  kubectl taint nodes worker-2 maintenance=true:NoSchedule-
  kubectl -n cka-sim get deploy ha-web
EOF
      ;;
  esac
}

# ==============================================================================
# AUTOMATED GRADERS
# ==============================================================================

grade_scenario() {
  local id="$1"
  local pass=0

  echo "Grading Scenario #${id} (Elapsed: $(elapsed_time))..."
  case "$id" in
    1)
      if cluster_nodes_ready \
         && ssh_cp "kubectl -n kube-system get pod -l component=kube-apiserver -o jsonpath='{.items[0].status.phase}'" 2>/dev/null | grep -q "Running"; then
        pass=1
      else
        echo "FAIL: API server is still unreachable or not all nodes are Ready."
      fi
      ;;
    2)
      local enabled ready conf_ok
      enabled="$(ssh_w1 "systemctl is-enabled kubelet 2>/dev/null || true")"
      conf_ok="$(ssh_w1 "sudo grep -q ':6443' /etc/kubernetes/kubelet.conf && echo yes || echo no")"
      ready="$(ssh_cp "kubectl get node worker1 -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' 2>/dev/null || true")"
      if [[ "$enabled" == "enabled" && "$conf_ok" == "yes" && "$ready" == "True" ]]; then
        pass=1
      else
        echo "FAIL: worker1 Ready='${ready:-unknown}', kubelet enabled='${enabled:-unknown}', kubelet.conf port 6443='${conf_ok}'."
      fi
      ;;
    3)
      local avail
      avail="$(ssh_cp "kubectl -n ${NS} get deploy web-check -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true")"
      if [[ "$avail" == "1" ]]; then
        pass=1
      else
        echo "FAIL: Deployment 'web-check' availableReplicas='${avail:-0}' (expected 1)."
      fi
      ;;
    4)
      ssh_cp "kubectl -n ${NS} delete pod sim-curl-test --ignore-not-found >/dev/null 2>&1 || true"
      if ssh_cp "kubectl -n ${NS} run sim-curl-test --image=busybox:1.36 --rm -i --restart=Never --quiet -- wget -qO- -T 3 http://api-svc.${NS}.svc.cluster.local:80 >/dev/null 2>&1"; then
        pass=1
      else
        echo "FAIL: HTTP request to http://api-svc.${NS}.svc.cluster.local:80 failed."
      fi
      ;;
    5)
      local deny_ok front_ok intruder_blocked
      deny_ok="$(ssh_cp "kubectl -n ${NS} get netpol default-deny-all -o name 2>/dev/null || true")"
      front_ok=0; intruder_blocked=0
      ssh_cp "kubectl -n ${NS} exec frontend -- wget -qO- -T 3 http://backend-svc:80 >/dev/null 2>&1" && front_ok=1 || true
      ssh_cp "kubectl -n ${NS} exec intruder -- wget -qO- -T 2 http://backend-svc:80 >/dev/null 2>&1" || intruder_blocked=1
      if [[ -n "$deny_ok" && "$front_ok" -eq 1 && "$intruder_blocked" -eq 1 ]]; then
        pass=1
      else
        echo "FAIL: default-deny-all present=$([[ -n $deny_ok ]] && echo yes || echo no), frontend_ok=${front_ok}, intruder_blocked=${intruder_blocked}."
      fi
      ;;
    6)
      local g l w d s
      g="$(ssh_cp "kubectl auth can-i get pods -n ${NS} --as=system:serviceaccount:${NS}:ops-auditor 2>/dev/null || true")"
      l="$(ssh_cp "kubectl auth can-i list pods -n ${NS} --as=system:serviceaccount:${NS}:ops-auditor 2>/dev/null || true")"
      w="$(ssh_cp "kubectl auth can-i watch pods -n ${NS} --as=system:serviceaccount:${NS}:ops-auditor 2>/dev/null || true")"
      d="$(ssh_cp "kubectl auth can-i delete pods -n ${NS} --as=system:serviceaccount:${NS}:ops-auditor 2>/dev/null || true")"
      s="$(ssh_cp "kubectl auth can-i list secrets -n ${NS} --as=system:serviceaccount:${NS}:ops-auditor 2>/dev/null || true")"
      if [[ "$g" == "yes" && "$l" == "yes" && "$w" == "yes" && "$d" == "no" && "$s" == "no" ]]; then
        pass=1
      else
        echo "FAIL: get=${g} list=${l} watch=${w} delete=${d}(want no) secrets=${s}(want no)."
      fi
      ;;
    7)
      local pvc_phase pv_name pod_phase
      pvc_phase="$(ssh_cp "kubectl -n ${NS} get pvc sim-pvc -o jsonpath='{.status.phase}' 2>/dev/null || true")"
      pv_name="$(ssh_cp "kubectl -n ${NS} get pvc sim-pvc -o jsonpath='{.spec.volumeName}' 2>/dev/null || true")"
      pod_phase="$(ssh_cp "kubectl -n ${NS} get pod storage-app -o jsonpath='{.status.phase}' 2>/dev/null || true")"
      if [[ "$pvc_phase" == "Bound" && "$pv_name" == "sim-pv" && "$pod_phase" == "Running" ]]; then
        pass=1
      else
        echo "FAIL: PVC phase='${pvc_phase}', volumeName='${pv_name}', pod phase='${pod_phase}'."
      fi
      ;;
    8)
      local avail w1_unsched w2_taint
      avail="$(ssh_cp "kubectl -n ${NS} get deploy ha-web -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true")"
      w1_unsched="$(ssh_cp "kubectl get node worker1 -o jsonpath='{.spec.unschedulable}' 2>/dev/null || true")"
      w2_taint="$(ssh_cp "kubectl get node worker-2 -o jsonpath='{.spec.taints[?(@.key==\"maintenance\")].key}' 2>/dev/null || true")"
      if [[ "$avail" == "2" && "$w1_unsched" != "true" && -z "$w2_taint" ]]; then
        pass=1
      else
        echo "FAIL: ha-web available='${avail:-0}' (want 2), worker1 unschedulable='${w1_unsched:-false}', worker-2 maintenance taint='${w2_taint:-none}'."
      fi
      ;;
  esac

  if [[ "$pass" -eq 1 ]]; then
    echo "PASS! Scenario #${id} solved in $(elapsed_time)."
    return 0
  fi
  return 1
}

reset_cluster() {
  echo "Reverting VMs (${VMS[*]}) to KVM snapshot '${SNAPSHOT_NAME}'..."
  for vm in "${VMS[@]}"; do
    sudo virsh snapshot-revert "$vm" "$SNAPSHOT_NAME" --running
  done
  rm -f "$STATE_FILE"
  echo "Waiting for API server and nodes to stabilize..."
  for _ in $(seq 1 20); do
    if cluster_nodes_ready; then
      echo "Cluster reset complete. All nodes Ready."
      return 0
    fi
    sleep 3
  done
  echo "Snapshots reverted. Verify manually: ssh -i ${CPLANE_KEY} ${SSH_USER}@${CPLANE_IP} kubectl get nodes"
}

usage() {
  cat <<EOF
Usage: $0 <command> [args]
  start [1-8]    Inject a random (or specific) CKA failure scenario
  check          Grade your fix (PASS/FAIL, zero spoilers)
  check answer   Grade your fix and display the official solution
  answer         Show root cause and exact solution for active drill
  hint           Show one diagnostic nudge
  status         Show active scenario ticket and elapsed timer
  list           List scenario numbers and domains
  reset          Revert all 3 VMs to KVM snapshot '${SNAPSHOT_NAME}'
EOF
  exit 1
}

CMD="${1:-}"
SUB="${2:-}"

case "$CMD" in
  start)
    verify_baseline
    if [[ -n "$SUB" ]]; then
      [[ "$SUB" =~ ^[1-8]$ ]] || { echo "Invalid scenario ID: $SUB (use 1-8)"; exit 1; }
      ID="$SUB"
    else
      ID=$(( (RANDOM % 8) + 1 ))
    fi
    echo "Injecting fault..."
    "inject_${ID}"
    save_state "$ID"
    print_ticket "$ID"
    ;;
  check)
    load_state
    grade_scenario "$SCENARIO_ID" || true
    if [[ "$SUB" == "answer" ]]; then
      echo ""
      print_answer "$SCENARIO_ID"
    fi
    ;;
  answer)
    load_state
    print_answer "$SCENARIO_ID"
    ;;
  hint)
    load_state
    print_hint "$SCENARIO_ID"
    ;;
  status)
    load_state
    print_ticket "$SCENARIO_ID"
    echo "Elapsed time: $(elapsed_time)"
    ;;
  list)
    cat <<'EOF'
1 - Troubleshooting: Control Plane API Server
2 - Troubleshooting: Worker Node Kubelet
3 - Troubleshooting: Control Plane Scheduler
4 - Services & Networking: Service Routing
5 - NetworkPolicy: Calico Default-Deny + Selective Ingress
6 - RBAC & Security: ServiceAccount Permissions
7 - Storage: PV / PVC Binding
8 - Maintenance & Scheduling: Cordon & Taints
EOF
    ;;
  reset)
    reset_cluster
    ;;
  *)
    usage
    ;;
esac