#!/usr/bin/env bash
# Install charts in a small cluster exactly as their README files say.
#
#   ./install-test.sh <chart directory>...
#
# Each README marks its install examples with an `<!-- install-test -->` line
# in front of the code block. Every marked block runs in a namespace of its
# own, with the chart reference and `--version <chart-version>` replaced by the
# chart directory. A block passes when each workload gets ready, stays up, logs
# no error, and answers a first request.
#
#   KUBECONFIG   Use this cluster. Without it the script makes a kind cluster
#                and removes it at the end.
#   IMAGE_TAG    Set `image.tag`, for a chart directory whose appVersion names
#                no published image.
#
# Needs helm, kubectl, curl and python3, and kind with Docker unless KUBECONFIG
# is set.
set -euo pipefail

[ $# -gt 0 ] || { sed -n '2,/^set /s/^# \{0,1\}//p' "$0" | sed '$d'; exit 2; }

CERT_MANAGER=v1.22.0
CERT_MANAGER_SHA256=31988d40b809e2a07393c3fbcb954601bc262fb50e2c6bfb394f8acf57a348fd
WORK=$(mktemp -d)
CLUSTER=""
FORWARD=""

cleanup() {
  [ -z "$FORWARD" ] || kill "$FORWARD" 2>/dev/null || true
  [ -z "$CLUSTER" ] || kind delete cluster --name "$CLUSTER" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

if [ -z "${KUBECONFIG:-}" ]; then
  export KUBECONFIG="$WORK/kubeconfig"
  CLUSTER="chart-install-$$"
  # Pods inherit the search domains of the host, and a wildcard record in one of
  # them takes every outside name.
  kind create cluster --name "$CLUSTER" --wait 180s --config - <<'YAML'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  dnsSearch: []
YAML
fi

# The marked blocks of a README, each as a file <dir>/<n>.sh.
blocks() { # <readme> <out dir> <chart name> <chart dir>
  python3 - "$@" <<'PY'
import re, sys
readme, out, name, chart = sys.argv[1:]
text = open(readme, encoding="utf-8").read()
found = re.findall(r"<!-- install-test -->\s*\n```(?:bash|sh)\n(.*?)\n```", text, re.S)
if len(found) != text.count("<!-- install-test -->"):
    sys.exit(f"{readme}: an install-test marker has no bash block directly after it")
if not found:
    sys.exit(f"{readme}: no block has the install-test marker")
ref = re.compile(rf"oci://\S+/{re.escape(name)}(?=\s)")
for n, block in enumerate(found, 1):
    if not ref.search(block):
        sys.exit(f"{readme}: marked block {n} does not install oci://…/{name}")
    block = ref.sub(chart, block)
    block = re.sub(r"--version\s+<chart-version>", "", block)
    open(f"{out}/{n}.sh", "w", encoding="utf-8").write(block + "\n")
PY
}

need_cert_manager() {
  kubectl get namespace cert-manager >/dev/null 2>&1 && return
  curl -fsSL --retry 3 --max-time 120 -o "$WORK/cert-manager.yaml" \
    "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER}/cert-manager.yaml"
  echo "$CERT_MANAGER_SHA256  $WORK/cert-manager.yaml" | sha256sum -c - >/dev/null
  kubectl apply -f "$WORK/cert-manager.yaml" >/dev/null
  kubectl -n cert-manager rollout status deployment --timeout=240s
}

# get <namespace> <service> <port> <path> <file>: prints the HTTP status.
get() {
  local local_port=$((20000 + RANDOM % 20000)) code=000
  kubectl -n "$1" port-forward "svc/$2" "$local_port:$3" >"$WORK/forward.log" 2>&1 &
  FORWARD=$!
  for _ in $(seq 20); do
    code=$(curl -s -m 10 -o "$5" -w '%{http_code}' "http://127.0.0.1:$local_port$4" || true)
    [ "$code" = 000 ] || break
    sleep 1
  done
  kill "$FORWARD" 2>/dev/null || true
  wait "$FORWARD" 2>/dev/null || true
  FORWARD=""
  echo "$code"
}

service_of() { # <namespace> <chart name>
  kubectl -n "$1" get service -l "app.kubernetes.io/name=$2" \
    -o jsonpath='{.items[0].metadata.name}'
}

first_request() { # <chart name> <namespace>
  local code
  case "$1" in
    mcpg-control-plane)
      code=$(get "$2" "$(service_of "$2" "$1")" 7843 / "$WORK/page")
      [ "$code" = 200 ] && grep -qi '<div id="root"' "$WORK/page" ||
        { echo "the console gives HTTP $code"; return 1; }
      code=$(get "$2" "$(service_of "$2" "$1")" 7843 /v1/meta "$WORK/meta")
      [ "$code" = 200 ] || { echo "the API gives HTTP $code"; return 1; }
      ;;
    mcpg)
      code=$(get "$2" "$(service_of "$2" "$1")" 8787 /health "$WORK/health")
      [ "$code" = 200 ] || { echo "the gateway gives HTTP $code"; return 1; }
      ;;
    mcpg-operator)
      # A server-side dry run goes through the admission webhook.
      kubectl -n "$2" apply --dry-run=server -f - <<'YAML'
apiVersion: mcpg.dev/v1alpha1
kind: MCPGGateway
metadata:
  name: install-test
spec:
  replicas: 1
  image: { tag: install-test }
  config: {}
YAML
      ;;
    *) echo "no first request is defined for $1"; return 1 ;;
  esac
}

show() { # <namespace>
  kubectl -n "$1" get pods,pvc -o wide || true
  kubectl -n "$1" get events --sort-by=.lastTimestamp | tail -15 || true
  for pod in $(kubectl -n "$1" get pods -o name); do
    echo "--- $pod"
    kubectl -n "$1" logs "$pod" --all-containers --tail=30 --prefix 2>&1 || true
    kubectl -n "$1" logs "$pod" --all-containers --tail=30 --previous 2>/dev/null || true
  done
}

run_block() { # <chart name> <namespace> <script>
  local name=$1 ns=$2 workload errors restarts
  kubectl create namespace "$ns" >/dev/null
  if grep -q 'certManager.enabled=true' "$3"; then need_cert_manager; fi
  # A block with its own --namespace names it in the README; the test keeps
  # every block apart instead.
  helm() {
    [ "$1" = install ] || { command helm "$@"; return; }
    command helm "$@" --namespace "$ns" ${IMAGE_TAG:+--set-string "image.tag=$IMAGE_TAG"}
  }
  # shellcheck disable=SC1090
  source "$3" >/dev/null || return 1
  unset -f helm
  for workload in $(kubectl -n "$ns" get deployment,statefulset -o name); do
    kubectl -n "$ns" rollout status "$workload" --timeout=300s || return 1
  done
  first_request "$name" "$ns" || return 1
  # Two rounds of the probes, then nothing may have ended in between.
  restarts=$(kubectl -n "$ns" get pods -l "app.kubernetes.io/name=$name" \
    -o jsonpath='{range .items[*]}{.status.containerStatuses[*].restartCount} {end}')
  sleep 35
  [ "$restarts" = "$(kubectl -n "$ns" get pods -l "app.kubernetes.io/name=$name" \
    -o jsonpath='{range .items[*]}{.status.containerStatuses[*].restartCount} {end}')" ] ||
    { echo "a container restarted"; return 1; }
  errors=$(kubectl -n "$ns" logs -l "app.kubernetes.io/name=$name" --all-containers --tail=-1 |
    grep -E '"level":"ERROR"|[[:space:]]ERROR[[:space:]]' || true)
  [ -z "$errors" ] || { echo "the log has errors:"; echo "$errors" | head -5; return 1; }
}

failed=0
for dir in "$@"; do
  chart=$(cd "$dir" && pwd)
  name=$(sed -n 's/^name:[[:space:]]*//p' "$chart/Chart.yaml" | head -1)
  mkdir -p "$WORK/$name"
  blocks "$chart/README.md" "$WORK/$name" "$name" "$chart"
  for script in "$WORK/$name"/*.sh; do
    n=$(basename "$script" .sh)
    ns="install-$name-$n"
    echo "── $name, example $n of its README"
    sed 's/^/   /' "$script"
    if run_block "$name" "$ns" "$script"; then
      echo "ok: $name, example $n"
    else
      echo "FAIL: $name, example $n"
      show "$ns"
      failed=1
    fi
    kubectl delete namespace "$ns" --wait=true --timeout=180s >/dev/null || true
  done
done
exit "$failed"
