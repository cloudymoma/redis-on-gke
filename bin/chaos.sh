#!/usr/bin/env bash
# Chaos failover & node-drain verification under live open-loop read/write load:
#   failover [--hard] [--duration 60s] [--rate 20000]   kill a primary pod mid-load
#   drain    [--duration 90s] [--rate 20000]            cordon+drain a primary's C4 node mid-load
set -euo pipefail

cd "$(dirname "$0")/.."
source bin/config.sh

usage() {
    echo "Usage:"
    echo "  $0 failover [--hard] [--duration 60s] [--rate 20000]"
    echo "  $0 drain    [--duration 90s] [--rate 20000]"
    exit 1
}

cluster_has_tls() {
    local tls_secret
    tls_secret="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" \
        -o jsonpath='{.spec.networking.tls.certificates.server.secretName}' 2>/dev/null || true)"
    [ -n "${tls_secret}" ]
}

valkey_exec_pod() {
    local pod="$1"
    shift
    local pw sni
    pw="$(kubectl get secret "${VALKEY_SECRET_NAME}" -n "${NAMESPACE}" -o jsonpath='{.data.default}' | base64 -d)"
    if cluster_has_tls; then
        sni="valkey-cluster.${NAMESPACE}.svc.cluster.local"
        # shellcheck disable=SC2016
        kubectl exec -n "${NAMESPACE}" "${pod}" -c server -- \
            env VALKEYCLI_USER=default VALKEYCLI_AUTH="${pw}" VALKEY_SNI="${sni}" \
            sh -c '
                ca="$(awk '\''$1=="tls-ca-cert-file"{gsub(/"/,"",$2); print $2; exit}'\'' /config/valkey.conf /config/live.conf 2>/dev/null || true)"
                if [ -n "$ca" ] && [ -f "$ca" ]; then
                    exec valkey-cli --tls --sni "$VALKEY_SNI" --cacert "$ca" --no-auth-warning "$@"
                fi
                exec valkey-cli --tls --sni "$VALKEY_SNI" --no-auth-warning "$@"
            ' -- "$@"
    else
        kubectl exec -n "${NAMESPACE}" "${pod}" -c server -- \
            env VALKEYCLI_USER=default VALKEYCLI_AUTH="${pw}" valkey-cli --no-auth-warning "$@"
    fi
}

sum_primary_keys() {
    local total=0 p role k
    for p in $(kubectl get pods -n "${NAMESPACE}" -l valkey.io/cluster=cluster \
        --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}'); do
        role="$(valkey_exec_pod "${p}" INFO replication 2>/dev/null | awk -F: '/^role:/{gsub(/\r/,"",$2); print $2}' || true)"
        if [ "${role}" = "master" ]; then
            k="$(valkey_exec_pod "${p}" DBSIZE 2>/dev/null | tr -dc '0-9' || echo 0)"
            total=$((total + ${k:-0}))
        fi
    done
    echo "${total}"
}

pick_primary_pod() {
    local p role
    for p in $(kubectl get pods -n "${NAMESPACE}" -l valkey.io/cluster=cluster \
        --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}'); do
        role="$(valkey_exec_pod "${p}" INFO replication 2>/dev/null | awk -F: '/^role:/{gsub(/\r/,"",$2); print $2}' || true)"
        if [ "${role}" = "master" ]; then
            echo "${p}"
            return 0
        fi
    done
    return 1
}

wait_cluster_ready() {
    local want_shards st
    want_shards="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" -o jsonpath='{.spec.shards}')"
    for _ in $(seq 1 90); do
        st="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" \
            -o jsonpath='{.status.state} {.status.readyShards}/{.spec.shards}' 2>/dev/null || true)"
        if [ "${st}" = "Ready ${want_shards}/${want_shards}" ]; then
            return 0
        fi
        sleep 3
    done
    echo "ERROR: ValkeyCluster did not converge to Ready ${want_shards}/${want_shards} (last: ${st})" >&2
    return 1
}

summarize_report() {
    local stress_log="$1"
    local report_html report_json
    report_html="$(grep -oE 'stress/reports/[^ ]+/report\.html' "${stress_log}" | tail -n 1 || true)"
    if [ -z "${report_html}" ]; then
        echo "WARNING: could not locate report.html path in stress output." >&2
        return 0
    fi
    report_json="${report_html%.html}.json"
    echo "=== Chaos Stress Report (${report_html}) ==="
    if [ -f "${report_json}" ] && command -v python3 >/dev/null 2>&1; then
        python3 - "${report_json}" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
s = d.get("summary", {})
print(f"  total_ops       : {s.get('total_ops')}")
print(f"  mean_ops_per_sec: {s.get('mean_ops_per_sec', 0):.1f}")
print(f"  p50 / p99 / p999: {s.get('p50_us',0)/1000:.2f}ms / {s.get('p99_us',0)/1000:.2f}ms / {s.get('p999_us',0)/1000:.2f}ms")
print(f"  max_latency     : {s.get('max_us',0)/1000:.2f}ms")
print(f"  max_fork        : {s.get('max_fork_us',0)/1000:.2f}ms")
print(f"  failovers_seen  : {s.get('failovers')}")
print(f"  total_errors    : {s.get('total_errors')} (error_rate={s.get('error_rate', 0)*100:.4f}%)")
print(f"  hit_ratio       : {s.get('hit_ratio', 0):.4f}")
PY
    else
        grep -E 'report written|EXIT_CODE=' "${stress_log}" || true
    fi
}

cmd="${1:-}"
[ -n "${cmd}" ] || usage
shift

hard="false"
duration="60s"
rate="20000"
if [ "${cmd}" = "drain" ]; then
    duration="90s"
fi

while [ "$#" -gt 0 ]; do
    case "$1" in
    --hard)
        hard="true"
        shift
        ;;
    --duration)
        duration="${2:-}"
        [ -n "${duration}" ] || usage
        shift 2
        ;;
    --rate)
        rate="${2:-}"
        [ -n "${rate}" ] || usage
        shift 2
        ;;
    *)
        echo "Unknown option '$1'" >&2
        usage
        ;;
    esac
done

case "${cmd}" in
failover | drain) ;;
*) usage ;;
esac

require_context
state="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" -o jsonpath='{.status.state}' 2>/dev/null || true)"
if [ "${state}" != "Ready" ]; then
    echo "ERROR: ValkeyCluster '${NAMESPACE}/cluster' must be Ready before chaos drill (current: ${state:-missing})." >&2
    exit 1
fi

target_pod="$(pick_primary_pod)"
[ -n "${target_pod}" ] || { echo "ERROR: no primary pod found." >&2; exit 1; }
target_node="$(kubectl get pod "${target_pod}" -n "${NAMESPACE}" -o jsonpath='{.spec.nodeName}')"
keys_before="$(sum_primary_keys)"
# Always preload the dedicated `chaos:` keyspace (~0.1s for 50k keys) so GETs
# measure realistic cache hits rather than cold misses on an unrelated prefix.
preload="true"

cfg_file="$(mktemp)"
stress_log="$(mktemp)"
stress_pid=""
cordoned_node=""
cleanup() {
    if [ -n "${cordoned_node}" ]; then
        kubectl uncordon "${cordoned_node}" >/dev/null 2>&1 || true
    fi
    if [ -n "${stress_pid}" ] && kill -0 "${stress_pid}" 2>/dev/null; then
        kill "${stress_pid}" 2>/dev/null || true
    fi
    rm -f "${cfg_file}" "${stress_log}"
}
trap cleanup EXIT

cat >"${cfg_file}" <<EOF
target:
  mode: cluster
  addrs: ["valkey-cluster:6379"]
  password_env: VALKEY_PASSWORD
  max_retries: 5
  dial_timeout: 5s
  read_timeout: 2s

workload:
  duration: ${duration}
  warmup: 5s
  concurrency: 64
  pipeline: 1
  read_ratio: 0.8
  key_space: 50000
  key_prefix: "chaos:"
  key_distribution: uniform
  value_size: 256
  preload: ${preload}
  rate_limit: ${rate}

metrics:
  interval: 1s
  server_interval: 2s
  percentiles: [50, 90, 95, 99, 99.9]

report:
  title: "valkey-cluster chaos ${cmd} (hard=${hard}, rate=${rate}/s)"
EOF

echo "=== Chaos Drill: ${cmd} (hard=${hard}) ==="
echo "  target primary : ${target_pod} on node ${target_node}"
echo "  keys before    : ${keys_before} (preload=${preload})"
echo "  load profile   : open-loop ${rate} ops/s for ${duration}"
echo

./stress/run.sh run "${cfg_file}" >"${stress_log}" 2>&1 &
stress_pid=$!

echo "Waiting for stress workload to enter measurement phase..."
entered=0
for _ in $(seq 1 120); do
    if grep -q 'measuring for' "${stress_log}" 2>/dev/null; then
        entered=1
        break
    fi
    if ! kill -0 "${stress_pid}" 2>/dev/null; then
        echo "ERROR: stress run exited before measurement phase:" >&2
        cat "${stress_log}" >&2
        exit 1
    fi
    sleep 2
done
[ "${entered}" -eq 1 ] || { echo "ERROR: timed out waiting for stress measurement phase." >&2; cat "${stress_log}" >&2; exit 1; }

echo "Steady-state load active; waiting 12s before injecting fault..."
sleep 12

t_fault=$(date +%s)
if [ "${cmd}" = "failover" ]; then
    if [ "${hard}" = "true" ]; then
        echo "[$(date +%H:%M:%S)] INJECTING HARD CRASH: kubectl delete pod ${target_pod} --grace-period=0 --force"
        kubectl delete pod "${target_pod}" --namespace "${NAMESPACE}" --grace-period=0 --force
    else
        echo "[$(date +%H:%M:%S)] INJECTING GRACEFUL FAILOVER: kubectl delete pod ${target_pod}"
        kubectl delete pod "${target_pod}" --namespace "${NAMESPACE}"
    fi
else
    echo "[$(date +%H:%M:%S)] INJECTING NODE DRAIN: kubectl drain ${target_node}"
    cordoned_node="${target_node}"
    kubectl drain "${target_node}" --ignore-daemonsets --delete-emptydir-data --timeout=180s
    echo "[$(date +%H:%M:%S)] Uncordoning ${target_node} so Hyperdisk pod can reattach/rejoin..."
    kubectl uncordon "${target_node}"
    cordoned_node=""
fi

echo "Waiting for ValkeyCluster to converge back to Ready..."
wait_cluster_ready
t_ready=$(date +%s)
echo "[$(date +%H:%M:%S)] ValkeyCluster converged to Ready in $((t_ready - t_fault))s after fault injection."

echo "Waiting for stress benchmark to finish and copy report..."
stress_rc=0
wait "${stress_pid}" || stress_rc=$?
stress_pid=""

echo
summarize_report "${stress_log}"

echo
echo "=== Post-chaos key & topology verification ==="
keys_after="$(sum_primary_keys)"
echo "  keys before: ${keys_before} | keys after: ${keys_after}"
./bin/valkey.sh verify-topology

if [ "${stress_rc}" -ne 0 ]; then
    echo "WARNING: stress runner exited with code ${stress_rc}; inspect report above." >&2
    exit "${stress_rc}"
fi
echo "=== CHAOS DRILL (${cmd}, hard=${hard}) PASSED ==="
