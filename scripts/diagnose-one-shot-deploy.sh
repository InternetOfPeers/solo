#!/usr/bin/env bash
# Diagnostic collector for a slow `solo one-shot single deploy`.
#
# What it does:
#   1. Optionally destroys any leftover one-shot deployment (CLEAN_BEFORE=1,
#      the default) so every run starts from a clean state.
#   2. Runs the one-shot deploy (or, with SKIP_DEPLOY=1, only samples an
#      already running deployment) while a background collector polls cluster,
#      container engine and consensus-node state every few seconds.
#   3. Archives everything into tmp/one-shot-diag-<timestamp>/ (under the
#      repository root) for offline analysis: timestamped deploy output,
#      polling samples, pod logs/YAMLs, events, PVCs, helm values,
#      consensus-node swirlds.log/hgcaa.log/config, solo's own logs and config
#      snapshots, container-engine state.
#   4. Optionally destroys the deployment after archiving (CLEAN_AFTER=1, the
#      default) so the next run starts clean again.
#
# The kind cluster itself is intentionally kept (its image cache is what makes
# consecutive runs faster); `solo one-shot single destroy` keeps it too.
#
# Solo needs network on EVERY command (deploy and destroy alike): each one runs
# "Setup chart manager", which updates the managed helm repos over the network
# even when they are already configured. The script probes that up front and
# aborts early when offline, instead of letting solo fail slowly (and worse,
# leave a managed repo removed from the helm config).
#
# Usage:
#   scripts/diagnose-one-shot-deploy.sh                 # clean -> deploy -> collect -> clean
#   SKIP_DEPLOY=1 scripts/diagnose-one-shot-deploy.sh   # sample a running deploy only
#
# Env overrides:
#   SOLO_BIN           solo executable (default: solo)
#   DEPLOY_ARGS        deploy arguments (default: "one-shot single deploy --minimal-setup --quiet-mode")
#   NAMESPACE          one-shot namespace (default: one-shot)
#   DEPLOYMENT         one-shot deployment name (default: one-shot, solo's ONE_SHOT_DEPLOYMENT_NAME)
#   POLL_INTERVAL      sampling interval in seconds (default: 5)
#   SKIP_DEPLOY        1 = do not run the deploy, just sample for COLLECT_SECONDS (disables cleanup)
#   COLLECT_SECONDS    sampling window in SKIP_DEPLOY mode (default: 300)
#   CLEAN_BEFORE       1 = destroy leftovers before deploying (default: 1; ignored with SKIP_DEPLOY=1)
#   CLEAN_AFTER        1 = destroy after archiving, also when the deploy failed (default: 1;
#                      0 = keep the environment for live inspection; ignored with SKIP_DEPLOY=1)
#   NS_DELETE_TIMEOUT  seconds to wait for namespace termination during cleanup (default: 300)
#   ALLOW_OFFLINE      1 = run even when the chart-repo probe fails (expected to fail at
#                      "Setup chart manager"; ignored with SKIP_DEPLOY=1)
#   CHART_REPO_PROBE_URL  URL the connectivity probe checks
#                      (default: the first helm repo solo manages)
#   HELM_BIN           helm executable (default: helm on PATH, else solo's bundled $SOLO_HOME/bin/helm)
#   TMP_DIR            archive directory (default: <repo-root>/tmp, gitignored)

set -u

SOLO_BIN="${SOLO_BIN:-solo}"
# Word splitting is intentional: DEPLOY_ARGS is a list of CLI arguments.
DEPLOY_ARGS="${DEPLOY_ARGS:-one-shot single deploy --minimal-setup --quiet-mode}"
NAMESPACE="${NAMESPACE:-one-shot}"
DEPLOYMENT="${DEPLOYMENT:-one-shot}"
POLL_INTERVAL="${POLL_INTERVAL:-5}"
SKIP_DEPLOY="${SKIP_DEPLOY:-0}"
COLLECT_SECONDS="${COLLECT_SECONDS:-300}"
CLEAN_BEFORE="${CLEAN_BEFORE:-1}"
CLEAN_AFTER="${CLEAN_AFTER:-1}"
NS_DELETE_TIMEOUT="${NS_DELETE_TIMEOUT:-300}"
ALLOW_OFFLINE="${ALLOW_OFFLINE:-0}"
CHART_REPO_PROBE_URL="${CHART_REPO_PROBE_URL:-https://hiero-ledger.github.io/hiero-json-rpc-relay/charts/index.yaml}"

SOLO_HOME_DIR="${SOLO_HOME:-$HOME/.solo}"

# Archives go to the repository's gitignored tmp/ directory. Resolved from the
# script location (scripts/..) so the output does not depend on the current
# working directory.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="${TMP_DIR:-$REPO_ROOT/tmp}"

# helm is often not on PATH: solo ships its own copy under $SOLO_HOME/bin and
# runs every helm operation through it. Fall back to that so the collected
# helm artifacts are not empty.
if [ -z "${HELM_BIN:-}" ]; then
  if command -v helm >/dev/null 2>&1; then
    HELM_BIN="$(command -v helm)"
  elif [ -x "$SOLO_HOME_DIR/bin/helm" ]; then
    HELM_BIN="$SOLO_HOME_DIR/bin/helm"
  else
    HELM_BIN="helm"
  fi
fi

# Fail fast when the deploy cannot even start, so the run does not produce an
# archive of an empty cluster. SKIP_DEPLOY=1 samples an existing deployment and
# legitimately does not need the solo binary.
if [ "$SKIP_DEPLOY" != "1" ] && ! command -v "$SOLO_BIN" >/dev/null 2>&1; then
  echo "error: solo executable not found (SOLO_BIN='$SOLO_BIN')." >&2
  echo "Set SOLO_BIN to the solo binary path, or run with SKIP_DEPLOY=1 to only" >&2
  echo "sample an already running deployment." >&2
  exit 1
fi

# Sampling a running deployment must not destroy it: cleanup would tear down
# the very thing being measured.
if [ "$SKIP_DEPLOY" = "1" ] && { [ "$CLEAN_BEFORE" = "1" ] || [ "$CLEAN_AFTER" = "1" ]; }; then
  echo "note: SKIP_DEPLOY=1 samples a running deployment; cleanup is disabled (it would destroy it)."
fi
if [ "$SKIP_DEPLOY" = "1" ]; then
  CLEAN_BEFORE=0
  CLEAN_AFTER=0
fi

OUT="$TMP_DIR/one-shot-diag-$(date -u +%Y%m%d-%H%M%S)"
COLLECT_LOG="$OUT/polls.log"
STOP_FILE="$OUT/.stop"
COLLECTOR_PID=""
CLEANED=0
INTERRUPTED=0
DEPLOY_RC=""
NETWORK_PREFLIGHT_STATUS="not run"

mkdir -p "$OUT"

# --------------------------------------------------------------------------
# helpers
# --------------------------------------------------------------------------

# record_sh <label> <command-string>: append a timestamped section running
# the command through bash -c, never aborting the collector on failure.
record_sh() {
  local label="$1"
  local cmd="$2"
  {
    printf '\n### [%s] %s :: %s\n' "$label" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$cmd"
    bash -c "$cmd" 2>&1 || printf '(command exited with code %s)\n' "$?"
  } >> "$COLLECT_LOG"
}

# network_node_pod: name of the first consensus node pod, empty if none yet.
network_node_pod() {
  kubectl -n "$NAMESPACE" --request-timeout=15s get pods \
    -l solo.hedera.com/type=network-node \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true
}

# clean_environment <log-file>: destroy any leftover one-shot deployment and
# make sure the namespace is gone, so a deploy starts from a clean state.
# Best-effort: `solo one-shot single destroy` removes the namespace when it
# owns it (and resets/disconnects the cluster reference without deleting the
# kind cluster); the kubectl steps are a safety net for orphaned or stuck
# namespaces and never fail the script.
# Output is teed to the terminal as well: the destroy plus the namespace wait
# can take a minute, and a silent terminal looks like a hang.
clean_environment() {
  local log_file="$1"
  local ns_output
  {
    printf '### cleanup started %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    if command -v "$SOLO_BIN" >/dev/null 2>&1; then
      printf '$ %s one-shot single destroy --deployment %s --quiet-mode\n' "$SOLO_BIN" "$DEPLOYMENT"
      "$SOLO_BIN" one-shot single destroy --deployment "$DEPLOYMENT" --quiet-mode 2>&1 \
        || printf '(solo destroy exited with code %s)\n' "$?"
    else
      echo '(solo binary not found; skipping solo destroy, falling back to namespace deletion)'
    fi
    if ns_output=$(kubectl get namespace "$NAMESPACE" 2>&1); then
      printf '$ kubectl delete namespace %s --ignore-not-found --wait=false\n' "$NAMESPACE"
      kubectl delete namespace "$NAMESPACE" --ignore-not-found --wait=false 2>&1 || true
      printf 'waiting up to %ss for namespace termination...\n' "$NS_DELETE_TIMEOUT"
      kubectl wait --for=delete "namespace/$NAMESPACE" --timeout="${NS_DELETE_TIMEOUT}s" 2>&1 \
        || printf '(WARNING: namespace %s still present after %ss; the next deploy may fail)\n' \
          "$NAMESPACE" "$NS_DELETE_TIMEOUT"
    else
      printf 'namespace %s not accessible or absent: %s\n' "$NAMESPACE" "$ns_output"
    fi
    printf '### cleanup finished %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  } 2>&1 | tee -a "$log_file"
}

# run_network_preflight: probe the first helm repo solo manages. Every solo
# command (deploy AND destroy) runs "Setup chart manager", which needs network
# even when all managed repos are already configured: it runs `helm repo
# update` against them, and on failure removes and re-adds each repo (also
# network). Running solo offline burns ~30s in download retries and leaves a
# managed repo removed from the helm config (the re-add fails before it can
# restore the entry), so abort up front instead — unless ALLOW_OFFLINE=1.
run_network_preflight() {
  if ! command -v curl >/dev/null 2>&1; then
    NETWORK_PREFLIGHT_STATUS="skipped (curl not available)"
    return
  fi

  local probe_out probe_rc
  probe_out="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "$CHART_REPO_PROBE_URL" 2>&1)"
  probe_rc=$?
  {
    echo "probe url : $CHART_REPO_PROBE_URL"
    echo "curl rc   : $probe_rc"
    echo "curl out  : $probe_out"
    if [ "$probe_rc" -eq 0 ]; then
      echo "result    : reachable (online)"
    else
      echo "result    : NOT reachable (offline?)"
    fi
  } > "$OUT/network-preflight.txt" 2>&1

  if [ "$probe_rc" -eq 0 ]; then
    NETWORK_PREFLIGHT_STATUS="ok (http $probe_out)"
  elif [ "$ALLOW_OFFLINE" = "1" ]; then
    NETWORK_PREFLIGHT_STATUS="forced (ALLOW_OFFLINE=1; probe failed: $probe_out)"
    echo "WARNING: chart repo probe failed ($CHART_REPO_PROBE_URL); continuing because ALLOW_OFFLINE=1." >&2
    echo "Solo commands will likely fail at 'Setup chart manager'." >&2
  else
    {
      echo ""
      echo "error: the chart repository probe failed, so solo commands would fail too:"
      echo "  $CHART_REPO_PROBE_URL"
      echo "  $probe_out"
      echo ""
      echo "Solo requires network on every command (deploy and destroy alike): 'Setup"
      echo "chart manager' updates the managed helm repos over the network even when"
      echo "they are already configured. Reconnect and re-run, or:"
      echo "  SKIP_DEPLOY=1 ...   sample a running deployment (no solo invocation)"
      echo "  ALLOW_OFFLINE=1 ... run anyway (expected to fail at 'Setup chart manager')"
    } >&2
    exit 2
  fi
}

# snapshot: one polling round appended to polls.log.
snapshot() {
  local net_pod
  net_pod="$(network_node_pod)"

  record_sh "context" "kubectl config current-context"
  record_sh "pods" "kubectl -n '$NAMESPACE' --request-timeout=15s get pods -o wide"
  record_sh "pvc" "kubectl -n '$NAMESPACE' --request-timeout=15s get pvc"
  record_sh "events" "kubectl -n '$NAMESPACE' --request-timeout=15s get events --sort-by=.metadata.creationTimestamp 2>/dev/null | tail -n 15"
  record_sh "docker-stats" "docker stats --no-stream 2>/dev/null || podman stats --no-stream 2>/dev/null || echo '(no docker/podman stats available)'"
  record_sh "host-top-cpu" "ps aux | sort -k3 -rn | head -n 12"
  record_sh "kubectl-top" "kubectl -n '$NAMESPACE' --request-timeout=15s top pods 2>/dev/null || echo '(metrics-server unavailable)'"

  if [ -n "$net_pod" ]; then
    record_sh "pod-status" \
      "kubectl -n '$NAMESPACE' --request-timeout=15s get pod '$net_pod' -o jsonpath='phase={.status.phase}|ready={range .status.containerStatuses[*]}{.name}={.ready} {end}|restarts={range .status.containerStatuses[*]}{.restartCount} {end}|init={range .status.initContainerStatuses[*]}{.name}={.state} {end}'"
    record_sh "platform-status" \
      "kubectl -n '$NAMESPACE' --request-timeout=15s exec '$net_pod' -c root-container -- curl -s --max-time 5 http://localhost:9999/metrics | grep platform_PlatformStatus"
  else
    record_sh "platform-status" "echo '(no network node pod yet)'"
  fi
}

# start_collector: background polling loop, stopped by touching $STOP_FILE.
start_collector() {
  (
    while [ ! -f "$STOP_FILE" ]; do
      snapshot
      sleep "$POLL_INTERVAL"
    done
  ) &
  COLLECTOR_PID=$!
}

# final_collection: full artifacts, run once after the deploy ends (also on
# Ctrl-C / TERM via the trap) so a hung or failed deploy still leaves data.
final_collection() {
  mkdir -p "$OUT/pods" "$OUT/consensus" "$OUT/solo-home"

  kubectl -n "$NAMESPACE" get pods -o wide > "$OUT/pods/pods.txt" 2>&1 || true
  kubectl -n "$NAMESPACE" get pvc -o wide > "$OUT/pods/pvc.txt" 2>&1 || true
  kubectl -n "$NAMESPACE" get events --sort-by=.metadata.creationTimestamp \
    > "$OUT/pods/events.txt" 2>&1 || true
  kubectl -n "$NAMESPACE" get configmap -o yaml > "$OUT/pods/configmaps.yaml" 2>&1 || true
  # Services matter for the NodePort-vs-port-forward analysis: one-shot exposes
  # gRPC/web/JSON-RPC through fixed NodePorts when the cluster was created with
  # the one-shot port mappings.
  kubectl -n "$NAMESPACE" get services,deployments,statefulsets,daemonsets -o wide \
    > "$OUT/pods/workloads.txt" 2>&1 || true
  kubectl get nodes -o wide > "$OUT/pods/nodes.txt" 2>&1 || true

  "$HELM_BIN" list -n "$NAMESPACE" -a > "$OUT/pods/helm-list.txt" 2>&1 || true
  local rel
  # Word splitting is intentional: one release name per iteration.
  # shellcheck disable=SC2046
  for rel in $("$HELM_BIN" list -n "$NAMESPACE" -a -q 2>/dev/null); do
    "$HELM_BIN" get values "$rel" -n "$NAMESPACE" > "$OUT/pods/helm-values-$rel.txt" 2>&1 || true
  done

  # Full logs and describe/YAML output for every pod, every container. The YAML
  # carries init-container states and PVC mounts with their timestamps.
  local pod
  for pod in $(kubectl -n "$NAMESPACE" get pods -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
    kubectl -n "$NAMESPACE" logs "$pod" --all-containers --timestamps --tail=-1 \
      > "$OUT/pods/$pod.log" 2>&1 || true
    kubectl -n "$NAMESPACE" describe pod "$pod" > "$OUT/pods/$pod.describe.txt" 2>&1 || true
    kubectl -n "$NAMESPACE" get pod "$pod" -o yaml > "$OUT/pods/$pod.yaml" 2>&1 || true
  done

  # Consensus node internals: swirlds log tail, the TSS/hinTS log (hgcaa.log),
  # node config, directory listings, and the key lifecycle lines (startup
  # phases, TSS/WRAPS, errors, status flips).
  local net_pod
  net_pod="$(network_node_pod)"
  if [ -n "$net_pod" ]; then
    local hgcapp_dir="/opt/hgcapp/services-hedera/HapiApp2.0"
    kubectl -n "$NAMESPACE" exec "$net_pod" -c root-container -- \
      tail -n 8000 "$hgcapp_dir/output/swirlds.log" > "$OUT/consensus/swirlds-tail.log" 2>&1 || true
    kubectl -n "$NAMESPACE" exec "$net_pod" -c root-container -- \
      cat "$hgcapp_dir/output/hgcaa.log" > "$OUT/consensus/hgcaa.log" 2>&1 || true
    kubectl -n "$NAMESPACE" exec "$net_pod" -c root-container -- \
      ls -la "$hgcapp_dir/output" > "$OUT/consensus/swirlds-dir.txt" 2>&1 || true
    kubectl -n "$NAMESPACE" exec "$net_pod" -c root-container -- \
      cat "$hgcapp_dir/data/config.txt" > "$OUT/consensus/config.txt" 2>&1 || true
    kubectl -n "$NAMESPACE" exec "$net_pod" -c root-container -- \
      ls -la "$hgcapp_dir/data" > "$OUT/consensus/data-dir.txt" 2>&1 || true
    grep -nE 'platform_PlatformStatus|ACTIVE|TSS|WRAPS|hinTS|threshold|genesis|Booting|state hash|MerkleDb|ERROR|Exception' \
      "$OUT/consensus/swirlds-tail.log" 2>/dev/null | tail -n 400 \
      > "$OUT/consensus/swirlds-key-lines.txt" || true
    grep -nE 'TSS|hinTS|WRAPS|threshold|[Dd]ealer|ready to sign|ERROR|Exception' \
      "$OUT/consensus/hgcaa.log" 2>/dev/null | tail -n 400 \
      > "$OUT/consensus/hgcaa-key-lines.txt" || true
  fi

  # Container engine and host state at the end.
  docker ps -a > "$OUT/docker-ps.txt" 2>&1 || true
  docker stats --no-stream > "$OUT/docker-stats-final.txt" 2>&1 || true
  docker images > "$OUT/docker-images.txt" 2>&1 || true
  {
    echo "### kind"
    kind version 2>&1 || echo '(kind not found)'
    kind get clusters 2>&1 || true
    echo
    echo "### kind containers"
    docker ps -a --filter name=kind 2>&1 || true
  } > "$OUT/kind.txt" 2>&1

  # Solo's own logs (info-level timeline of every task, including the
  # "attempt N/300" polling titles) and config snapshots (local state:
  # deployments/contexts/cluster refs; solo-config.yaml: user overrides such
  # as the tss section). The remote config is a configmap in the namespace and
  # is already covered by pods/configmaps.yaml.
  local solo_home="$SOLO_HOME_DIR"
  if [ -d "$solo_home/logs" ]; then
    mkdir -p "$OUT/solo-logs"
    local f
    for f in solo.log solo.ndjson hashgraph-sdk.log; do
      [ -f "$solo_home/logs/$f" ] && cp "$solo_home/logs/$f" "$OUT/solo-logs/$f"
    done
  fi
  local cfg
  for cfg in local-config.yaml solo-config.yaml; do
    [ -f "$solo_home/$cfg" ] && cp "$solo_home/$cfg" "$OUT/solo-home/$cfg"
  done

  # Phase timeline: timestamped deploy-output lines for the main phases,
  # including the start-phase waits (TSS, gRPC readiness, ACTIVE, stakes).
  if [ -f "$OUT/deploy-output.txt" ]; then
    grep -E 'Initialize|Deploy block node|Deploy network node|Deploy consensus node|Setup consensus node|Start consensus node|Create Accounts|Deploy mirror node|Enable mirror pinger|ACTIVE|Wait for|TSS|gRPC|stakes|Finish|Deploy Solo components' \
      "$OUT/deploy-output.txt" > "$OUT/phase-timeline.txt" 2>/dev/null || true
  fi
}

cleanup() {
  [ "$CLEANED" -eq 1 ] && return
  CLEANED=1
  touch "$STOP_FILE"
  [ -n "$COLLECTOR_PID" ] && wait "$COLLECTOR_PID" 2>/dev/null
  # On SIGINT/SIGTERM the trap can fire before DEPLOY_RC/DEPLOY_DURATION are
  # assigned, so derive the duration here from the start stamp instead.
  if [ -z "${DEPLOY_DURATION:-}" ] && [ -n "${DEPLOY_START_EPOCH:-}" ]; then
    DEPLOY_DURATION=$(( $(date +%s) - DEPLOY_START_EPOCH ))
  fi
  final_collection

  # Post-run cleanup only on a normal exit: after Ctrl-C the user is already
  # tearing things down, and the next run's CLEAN_BEFORE handles leftovers.
  local clean_before_status="disabled"
  local clean_after_status
  [ -f "$OUT/cleanup-pre.txt" ] && clean_before_status="done (see cleanup-pre.txt)"
  if [ "$CLEAN_AFTER" = "1" ] && [ "$INTERRUPTED" -ne 1 ]; then
    clean_environment "$OUT/cleanup-post.txt"
    clean_after_status="done (see cleanup-post.txt)"
  elif [ "$INTERRUPTED" -eq 1 ]; then
    clean_after_status="skipped (interrupted; the next run's CLEAN_BEFORE will clean up)"
  else
    clean_after_status="disabled (environment kept for live inspection)"
  fi

  {
    echo "one-shot deploy diagnostics"
    echo "==========================="
    echo "output directory : $OUT"
    echo "deploy exit code : ${DEPLOY_RC:-interrupted or not run}"
    echo "deploy duration  : ${DEPLOY_DURATION:-<n/a>} s"
    echo "namespace        : $NAMESPACE"
    echo "deployment       : $DEPLOYMENT"
    echo "poll interval    : ${POLL_INTERVAL}s"
    echo "network preflight: $NETWORK_PREFLIGHT_STATUS"
    echo "clean before     : $clean_before_status"
    echo "clean after      : $clean_after_status"
    echo ""
    echo "artifacts:"
    du -sh "$OUT" 2>/dev/null
    ls -1 "$OUT"
  } > "$OUT/summary.txt"

  echo ""
  echo "Diagnostics archived in: $OUT"
  echo "Start with: $OUT/summary.txt, $OUT/phase-timeline.txt, $OUT/polls.log"
}

# --------------------------------------------------------------------------
# environment snapshot
# --------------------------------------------------------------------------

{
  echo "collected at     : $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "os              : $(uname -a)"
  echo "cpus            : $(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo unknown)"
  echo "memory          :"
  free -m 2>/dev/null || vm_stat 2>/dev/null || echo "  unknown"
  echo "disk            :"
  df -h 2>/dev/null | head -n 10
  echo "uptime          : $(uptime)"
  echo "kubectl         : $(command -v kubectl || echo missing)"
  echo "helm            : $HELM_BIN"
  echo "docker          : $(command -v docker || echo missing)"
  echo "solo            : $(command -v "$SOLO_BIN" 2>/dev/null || echo "$SOLO_BIN not on PATH")"
  echo "solo version    : $("$SOLO_BIN" --version --output wide 2>&1 | head -n 1 || echo unknown)"
  echo "kubectl version : $(kubectl version --client 2>&1 | head -n 1 || echo missing)"
  echo "helm version    : $("$HELM_BIN" version --short 2>&1 || echo missing)"
  echo "docker version  : $(docker version --format 'server={{.Server.Version}}' 2>&1 || echo missing)"
  echo "kind version    : $(kind version 2>&1 || echo missing)"
  echo "kind clusters   : $(kind get clusters 2>&1 | tr '\n' ' ' || echo none)"
  echo "kube context    : $(kubectl config current-context 2>/dev/null || echo none)"
} > "$OUT/environment.txt" 2>&1

# --------------------------------------------------------------------------
# network preflight (before the trap, so an aborted offline run leaves only
# network-preflight.txt in the archive instead of a full collection)
# --------------------------------------------------------------------------

if [ "$SKIP_DEPLOY" = "1" ]; then
  NETWORK_PREFLIGHT_STATUS="skipped (SKIP_DEPLOY=1; no solo invocation)"
else
  run_network_preflight
fi

trap 'INTERRUPTED=1; cleanup' INT TERM
trap cleanup EXIT

# --------------------------------------------------------------------------
# pre-run cleanup, then run
# --------------------------------------------------------------------------

if [ "$CLEAN_BEFORE" = "1" ]; then
  echo "Cleaning leftover deployment before the run (log: $OUT/cleanup-pre.txt)..."
  clean_environment "$OUT/cleanup-pre.txt"
fi

start_collector

DEPLOY_START_EPOCH=$(date +%s)

if [ "$SKIP_DEPLOY" = "1" ]; then
  echo "SKIP_DEPLOY=1: sampling an already running deployment for ${COLLECT_SECONDS}s"
  DEPLOY_RC="skipped"
  sleep "$COLLECT_SECONDS"
else
  echo "Running: $SOLO_BIN $DEPLOY_ARGS"
  echo "(output is timestamped and tee'd to $OUT/deploy-output.txt; Ctrl-C still collects diagnostics)"
  echo ""
  # The child sees a pipe, so listr renders line-by-line; the prefixer adds a
  # UTC timestamp to every line, which is what makes phase durations measurable.
  # Word splitting is intentional: DEPLOY_ARGS is a list of CLI arguments.
  # shellcheck disable=SC2086
  "$SOLO_BIN" $DEPLOY_ARGS 2>&1 \
    | while IFS= read -r line; do
        printf '%s | %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$line"
      done \
    | tee "$OUT/deploy-output.txt"
  DEPLOY_RC="${PIPESTATUS[0]}"
fi

DEPLOY_END_EPOCH=$(date +%s)
DEPLOY_DURATION=$((DEPLOY_END_EPOCH - DEPLOY_START_EPOCH))

# cleanup() runs via the EXIT trap.