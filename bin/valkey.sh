#!/usr/bin/env bash
# Valkey workload lifecycle:
#   deploy <cluster|sentinel|demo>   deploy/update topology (official operator / chart)
#   scale <n> [--force]              set ValkeyCluster shard count with safety guards
#   verify-topology                  assert 16384 slots + distinct node (& AZ in multi-AZ)
#   alerts                           apply GKE Managed Prometheus alerting rules
#   status                           show CRs, Helm releases, pods, services, PDBs, PVCs
#   password [default|sentinel]      print generated password from Secret
#   clean [--purge]                  delete workloads; --purge removes PVCs, backups, stress, secret
set -euo pipefail

cd "$(dirname "$0")/.."
source bin/config.sh

usage() {
    echo "Usage: $0 {deploy <cluster|sentinel|demo>|scale <n> [--force]|verify-topology|alerts|status|password [default|sentinel]|clean [--purge]}"
    exit 1
}

ensure_namespace() {
    kubectl get namespace "${NAMESPACE}" >/dev/null 2>&1 ||
        kubectl create namespace "${NAMESPACE}"
}

ensure_secret() {
    if ! kubectl get secret "${VALKEY_SECRET_NAME}" -n "${NAMESPACE}" >/dev/null 2>&1; then
        echo "Generating Valkey & Sentinel password secret '${VALKEY_SECRET_NAME}'"
        # openssl rand -hex 16 emits 32 hex chars without a pipeline (no SIGPIPE under pipefail).
        kubectl create secret generic "${VALKEY_SECRET_NAME}" \
            --namespace "${NAMESPACE}" \
            --from-literal=default="$(openssl rand -hex 16)" \
            --from-literal=sentinel="$(openssl rand -hex 16)"
    fi
}

ensure_tls_secret() {
    if [ "${TLS_ENABLED}" != "true" ]; then
        return 0
    fi
    if ! kubectl get secret "${TLS_SECRET_NAME}" -n "${NAMESPACE}" >/dev/null 2>&1; then
        echo "ERROR: TLS_ENABLED=true but Secret '${NAMESPACE}/${TLS_SECRET_NAME}' does not exist." >&2
        echo "Provision certs with cert-manager:" >&2
        echo "  ./bin/tls.sh install && ./bin/tls.sh setup" >&2
        echo "Or create '${TLS_SECRET_NAME}' manually with keys: ca.crt, tls.crt, tls.key." >&2
        exit 1
    fi
    local key val
    for key in ca.crt tls.crt tls.key; do
        val="$(kubectl get secret "${TLS_SECRET_NAME}" -n "${NAMESPACE}" -o "jsonpath={.data.${key//./\\.}}" 2>/dev/null || true)"
        if [ -z "${val}" ]; then
            echo "ERROR: TLS Secret '${NAMESPACE}/${TLS_SECRET_NAME}' is missing key '${key}'." >&2
            exit 1
        fi
    done
}

ensure_helm_repo() {
    helm repo add "${VALKEY_HELM_REPO_NAME}" "${VALKEY_HELM_REPO_URL}" --force-update >/dev/null
    helm repo update "${VALKEY_HELM_REPO_NAME}" >/dev/null
}

ensure_operator_crd() {
    if ! kubectl get crd valkeyclusters.valkey.io >/dev/null 2>&1; then
        echo "ERROR: CRD 'valkeyclusters.valkey.io' not found. Install the official operator first:" >&2
        echo "  ./bin/operator.sh install" >&2
        exit 1
    fi
}

# Detect how many zones VALKEY_POOL spans (1 in demo / SINGLE_ZONE=true, 3 in multi-AZ).
valkey_pool_zone_count() {
    if [ "${PROFILE}" = "demo" ] || [ "${SINGLE_ZONE}" = "true" ]; then
        echo 1
        return
    fi
    local locs count
    locs="$(gcloud container node-pools describe "${VALKEY_POOL}" \
        --project "${PROJECT_ID}" --cluster "${CLUSTER_NAME}" "${LOCATION_FLAG}" \
        --format='value(locations)' 2>/dev/null || true)"
    if [ -n "${locs}" ]; then
        count="$(printf '%s\n' "${locs}" | tr ';,' '\n' | awk 'NF{c++} END{print c+0}')"
        if [ "${count}" -gt 0 ]; then
            echo "${count}"
            return
        fi
    fi
    # Fallback to distinct zones observed on existing Kubernetes nodes in VALKEY_POOL.
    count="$(kubectl get nodes -l "cloud.google.com/gke-nodepool=${VALKEY_POOL}" \
        -o jsonpath='{range .items[*]}{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}{end}' 2>/dev/null |
        awk 'NF && !seen[$0]++ {c++} END{print c+0}')"
    if [ "${count}" -gt 0 ]; then
        echo "${count}"
        return
    fi
    echo 3
}

# Count only Ready + schedulable nodes in VALKEY_POOL. When Cluster Autoscaler
# is enabled on the node pool, allow scheduling up to the pool's autoscaling
# ceiling (CA will provision the remaining nodes for Pending pods).
require_capacity() {
    local need="$1" what="$2" ready_nodes max_cap zone_count ca_max hint
    ready_nodes="$(kubectl get nodes -l "cloud.google.com/gke-nodepool=${VALKEY_POOL}" \
        -o jsonpath='{range .items[*]}{.spec.unschedulable}{"|"}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{"\n"}{end}' |
        awk -F'|' '$1 != "true" && $2 == "True" {c++} END {print c+0}')"

    if [ "${ready_nodes}" -ge "${need}" ]; then
        return 0
    fi

    zone_count="$(valkey_pool_zone_count)"
    ca_max="$(gcloud container node-pools describe "${VALKEY_POOL}" \
        --project "${PROJECT_ID}" --cluster "${CLUSTER_NAME}" "${LOCATION_FLAG}" \
        --format='value(autoscaling.maxNodeCount)' 2>/dev/null || true)"
    if [ -n "${ca_max}" ] && [ "${ca_max}" -gt 0 ]; then
        max_cap=$((ca_max * zone_count))
        if [ "${max_cap}" -ge "${need}" ]; then
            echo "NOTE: ${what} needs ${need} nodes (${ready_nodes} ready now); Cluster Autoscaler ceiling is ${max_cap} and will provision remaining nodes automatically."
            return 0
        fi
        echo "ERROR: ${what} needs ${need} nodes, exceeding Cluster Autoscaler ceiling ${max_cap} (${ca_max}/zone x ${zone_count} zone(s))." >&2
        echo "Raise pool max-nodes first: gcloud container clusters update ${CLUSTER_NAME} --project ${PROJECT_ID} ${LOCATION_FLAG} --enable-autoscaling --node-pool ${VALKEY_POOL} --min-nodes ${MIN_NODES} --max-nodes $(((need + zone_count - 1) / zone_count))" >&2
        exit 1
    fi

    if [ "${zone_count}" -eq 1 ]; then
        hint="./bin/gke.sh scale ${need}"
    else
        hint="./bin/gke.sh scale $(((need + zone_count - 1) / zone_count))   # nodes per zone, x${zone_count} zones"
    fi
    echo "ERROR: ${what} needs ${need} Ready+schedulable nodes in pool '${VALKEY_POOL}', found ${ready_nodes}." >&2
    echo "Add nodes first: ${hint}" >&2
    exit 1
}

apply_pod_monitoring() {
    if kubectl get crd podmonitorings.monitoring.googleapis.com >/dev/null 2>&1; then
        sed -e "s|__NAMESPACE__|${NAMESPACE}|g" \
            -e "s|__OPERATOR_NAMESPACE__|${OPERATOR_NAMESPACE}|g" \
            templates/podmonitoring.yml | kubectl apply -f -
    else
        echo "NOTE: GMP PodMonitoring CRD not found; skipping PodMonitoring."
    fi
}

first_cluster_pod() {
    kubectl get pods -n "${NAMESPACE}" -l valkey.io/cluster=cluster \
        --field-selector=status.phase=Running \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true
}

cluster_has_tls() {
    local tls_secret
    tls_secret="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" \
        -o jsonpath='{.spec.networking.tls.certificates.server.secretName}' 2>/dev/null || true)"
    [ -n "${tls_secret}" ]
}

valkey_exec_cluster() {
    local pod="$1"
    shift
    local pw sni
    pw="$(kubectl get secret "${VALKEY_SECRET_NAME}" -n "${NAMESPACE}" -o jsonpath='{.data.default}' | base64 -d)"
    # The official valkey-operator sets VALKEYCLI_USER=_operator in the server
    # container for health probes; explicitly override it to 'default'.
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

verify_topology() {
    local pod nodes_out node_zones pod_map zone_count enforce_az
    pod="$(first_cluster_pod)"
    if [ -z "${pod}" ]; then
        echo "ERROR: no Running pod found for ValkeyCluster 'cluster' in namespace '${NAMESPACE}'." >&2
        exit 1
    fi
    nodes_out="$(valkey_exec_cluster "${pod}" CLUSTER NODES)"

    # Build pod -> node|zone lookup table in 2 API calls (no per-pod node lookup).
    node_zones="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}{end}')"
    pod_map="$(awk '
      FNR == NR { nz[$1] = ($2 != "" ? $2 : "unknown"); next }
      NF >= 3 { printf("%s %s %s %s\n", $1, $2, $3, ($3 in nz ? nz[$3] : "unknown")) }
    ' <(printf '%s\n' "${node_zones}") <(kubectl get pods -n "${NAMESPACE}" -l valkey.io/cluster=cluster \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.podIP}{" "}{.spec.nodeName}{"\n"}{end}'))"

    zone_count="$(valkey_pool_zone_count)"
    enforce_az="1"
    if [ "${PROFILE}" = "demo" ] || [ "${SINGLE_ZONE}" = "true" ] || [ "${zone_count}" -le 1 ]; then
        enforce_az="0"
    fi

    echo "=== Pod Placement (Pod | IP | Node | Zone) ==="
    printf '%s\n' "${pod_map}" | column -t
    echo

    awk -v enforce_az="${enforce_az}" '
      FNR == NR {
        pod_node[$1] = $3; pod_zone[$1] = $4
        ip_node[$2] = $3;  ip_zone[$2] = $4
        ip_pod[$2] = $1
        next
      }
      function resolve_pod(addr,   a, hp, p) {
        split(addr, a, ",")
        if (a[2] != "") {
          split(a[2], p, ".")
          return p[1]
        }
        split(a[1], hp, "@")
        split(hp[1], hp, ":")
        return (hp[1] in ip_pod) ? ip_pod[hp[1]] : hp[1]
      }
      {
        id = $1; addr = $2; flags = $3; mid = $4; link = $8
        p = resolve_pod(addr)
        node = (p in pod_node) ? pod_node[p] : "unknown"
        zone = (p in pod_zone) ? pod_zone[p] : "unknown"
        if (flags ~ /fail/ || flags ~ /noaddr/) {
          printf("FAIL: node %s (%s) has unhealthy flags: %s\n", p, id, flags) > "/dev/stderr"
          bad++
          next
        }
        if (flags ~ /master/) {
          s = 0
          for (i = 9; i <= NF; i++) {
            if ($i ~ /^\[/) { open_slots++; continue }
            if (index($i, "-") > 0) { split($i, r, "-"); s += (r[2] - r[1] + 1) }
            else if ($i ~ /^[0-9]+$/) { s += 1 }
          }
          total_slots += s
          m_pod[id] = p; m_node[id] = node; m_zone[id] = zone; m_slots[id] = s
        } else if (flags ~ /slave/) {
          r_pod[id] = p; r_node[id] = node; r_zone[id] = zone; r_mid[id] = mid; r_link[id] = link
          m_replicas[mid]++
        }
      }
      END {
        printf("Covered slots : %d / 16384 (open migrating/importing: %d)\n", total_slots, open_slots)
        if (total_slots != 16384) { print "FAIL: slots not fully covered" > "/dev/stderr"; bad++ }
        if (open_slots > 0) { print "FAIL: open migrating/importing slots present" > "/dev/stderr"; bad++ }
        for (id in m_pod) {
          printf("Shard primary %-22s node=%-36s zone=%-15s slots=%d replicas=%d\n", m_pod[id], m_node[id], m_zone[id], m_slots[id], m_replicas[id]+0)
        }
        for (rid in r_pod) {
          mid = r_mid[rid]
          printf("      replica %-22s node=%-36s zone=%-15s link=%s -> primary=%s\n", r_pod[rid], r_node[rid], r_zone[rid], r_link[rid], m_pod[mid])
          if (r_link[rid] != "connected") {
            printf("FAIL: replica %s link state is %s\n", r_pod[rid], r_link[rid]) > "/dev/stderr"; bad++
          }
          if (r_node[rid] == m_node[mid]) {
            printf("FAIL: primary %s and replica %s share node %s\n", m_pod[mid], r_pod[rid], r_node[rid]) > "/dev/stderr"; bad++
          }
          if (enforce_az == "1" && r_zone[rid] == m_zone[mid]) {
            printf("FAIL: primary %s and replica %s share AZ %s\n", m_pod[mid], r_pod[rid], r_zone[rid]) > "/dev/stderr"; bad++
          }
        }
        if (bad > 0) exit 1
        if (enforce_az == "1") {
          print "OK: topology verified (16384 slots, distinct node & AZ per shard)."
        } else {
          print "OK: topology verified (16384 slots, distinct node per shard; single-zone mode)."
        }
      }
    ' <(printf '%s\n' "${pod_map}") <(printf '%s\n' "${nodes_out}")
}

case "${1:-}" in
deploy)
    require_context
    topology="${2:-}"
    ensure_namespace
    ensure_secret

    # Guard against accidental TLS downgrade when re-running `deploy` (e.g.
    # vertical scaling) in a fresh shell without TLS_ENABLED=true exported.
    if [ "${TLS_ENABLED}" != "true" ]; then
        live_tls_secret=""
        case "${topology}" in
        cluster)
            live_tls_secret="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" \
                -o jsonpath='{.spec.networking.tls.certificates.server.secretName}' 2>/dev/null || true)"
            ;;
        sentinel)
            if kubectl get statefulset valkey-sentinel -n "${NAMESPACE}" \
                -o jsonpath='{.spec.template.spec.volumes[*].name}' 2>/dev/null | grep -qE '(^|[[:space:]])([^[:space:]]*-)?tls([[:space:]]|$)'; then
                live_tls_secret="${TLS_SECRET_NAME}"
            fi
            ;;
        demo)
            if kubectl get deployment valkey-standalone -n "${NAMESPACE}" \
                -o jsonpath='{.spec.template.spec.volumes[*].name}' 2>/dev/null | grep -qE '(^|[[:space:]])([^[:space:]]*-)?tls([[:space:]]|$)'; then
                live_tls_secret="${TLS_SECRET_NAME}"
            fi
            ;;
        esac
        if [ -n "${live_tls_secret}" ]; then
            echo "Keeping live TLS enabled (secret '${live_tls_secret}'); refusing silent downgrade to plaintext."
            TLS_ENABLED="true"
            TLS_SECRET_NAME="${live_tls_secret}"
        fi
    fi

    ensure_tls_secret

    if [ "${TLS_ENABLED}" = "true" ]; then
        tls_block_sed='/# tls:/d'
        tls_existing_secret="${TLS_SECRET_NAME}"
    else
        tls_block_sed='/# tls:begin/,/# tls:end/d'
        tls_existing_secret=""
    fi

    if [ "${PROFILE}" = "prod" ]; then
        pool_block_sed='/# valkey-pool:/d'
    else
        pool_block_sed='/# valkey-pool:begin/,/# valkey-pool:end/d'
    fi

    case "${topology}" in
    cluster)
        ensure_operator_crd
        template="templates/valkey.cluster.yml"
        shards="$(awk '/^  shards:/ {print $2; exit}' "${template}")"
        replicas="$(awk '/^  replicasPerShard:/ {print $2; exit}' "${template}")"
        shards_sed="s/^$//"

        live_shards="$(kubectl get valkeycluster cluster --namespace "${NAMESPACE}" \
            --ignore-not-found -o jsonpath='{.spec.shards}')"
        if [ -n "${live_shards}" ] && [ "${live_shards}" != "${shards}" ]; then
            echo "Keeping live shards=${live_shards} (template: ${shards}); change shards with: $0 scale <n>"
            shards="${live_shards}"
            shards_sed="s/^  shards: [0-9]*/  shards: ${shards}/"
        fi

        zone_count="$(valkey_pool_zone_count)"
        if [ "${PROFILE}" = "demo" ] || [ "${SINGLE_ZONE}" = "true" ] || [ "${zone_count}" -le 1 ]; then
            shard_zone_spread="Disabled"
            primary_zone_spread="Disabled"
            zone_mode_desc="single-zone"
        else
            shard_zone_spread="Required"
            primary_zone_spread="Preferred"
            zone_mode_desc="multi-AZ (${zone_count} zones)"
        fi

        require_capacity "$((shards * (1 + replicas)))" "ValkeyCluster (${shards} shards x $((1 + replicas)) pods)"
        sed -e "${shards_sed}" \
            -e "${tls_block_sed}" \
            -e "${pool_block_sed}" \
            -e "s|__VALKEY_IMAGE__|${VALKEY_IMAGE}|g" \
            -e "s|__EXPORTER_IMAGE__|${EXPORTER_IMAGE}|g" \
            -e "s|__SECRET_NAME__|${VALKEY_SECRET_NAME}|g" \
            -e "s|__TLS_SECRET_NAME__|${TLS_SECRET_NAME}|g" \
            -e "s|__VALKEY_NODE_LABEL_KEY__|${VALKEY_NODE_LABEL_KEY}|g" \
            -e "s|__VALKEY_NODE_LABEL_VALUE__|${VALKEY_NODE_LABEL_VALUE}|g" \
            -e "s|__VALKEY_TAINT_KEY__|${VALKEY_TAINT_KEY}|g" \
            -e "s|__VALKEY_TAINT_VALUE__|${VALKEY_TAINT_VALUE}|g" \
            -e "s|__SHARD_ZONE_SPREAD__|${shard_zone_spread}|g" \
            -e "s|__PRIMARY_ZONE_SPREAD__|${primary_zone_spread}|g" \
            "${template}" | kubectl apply --namespace "${NAMESPACE}" -f -

        sed -e "s|__NAMESPACE__|${NAMESPACE}|g" \
            -e "s|__OPERATOR_NAMESPACE__|${OPERATOR_NAMESPACE}|g" \
            templates/networkpolicy.cluster.yml | kubectl apply -f -

        apply_pod_monitoring
        echo
        echo "Deployed ValkeyCluster 'cluster' (${VALKEY_IMAGE}, ${zone_mode_desc}, tls=${TLS_ENABLED}). Watch progress with:"
        echo "  kubectl get valkeycluster,pods -n ${NAMESPACE} -w"
        ;;
    sentinel)
        require_capacity 3 "Valkey Sentinel HA (3 Valkey data pods on ${VALKEY_POOL} + 3 Sentinel pods on ${SYSTEM_POOL})"
        ensure_helm_repo
        values_file="$(mktemp)"
        trap 'rm -f "${values_file}"' EXIT
        sed -e "${pool_block_sed}" \
            -e "s|__VALKEY_TAG__|${VALKEY_TAG}|g" \
            -e "s|__EXPORTER_TAG__|${EXPORTER_TAG}|g" \
            -e "s|__SECRET_NAME__|${VALKEY_SECRET_NAME}|g" \
            -e "s|__TLS_ENABLED__|${TLS_ENABLED}|g" \
            -e "s|__TLS_EXISTING_SECRET__|${tls_existing_secret}|g" \
            -e "s|__VALKEY_NODE_LABEL_KEY__|${VALKEY_NODE_LABEL_KEY}|g" \
            -e "s|__VALKEY_NODE_LABEL_VALUE__|${VALKEY_NODE_LABEL_VALUE}|g" \
            -e "s|__VALKEY_TAINT_KEY__|${VALKEY_TAINT_KEY}|g" \
            -e "s|__VALKEY_TAINT_VALUE__|${VALKEY_TAINT_VALUE}|g" \
            templates/valkey.sentinel.values.yml >"${values_file}"
        helm upgrade --install valkey-sentinel "${VALKEY_HELM_REPO_NAME}/valkey" \
            --version "${VALKEY_CHART_VERSION}" \
            --namespace "${NAMESPACE}" \
            --values "${values_file}"
        apply_pod_monitoring
        echo
        echo "Deployed Valkey Sentinel HA ('valkey-sentinel', ${VALKEY_IMAGE}, tls=${TLS_ENABLED}). Watch progress with:"
        echo "  kubectl get pods -n ${NAMESPACE} -w"
        ;;
    demo)
        ensure_helm_repo
        values_file="$(mktemp)"
        trap 'rm -f "${values_file}"' EXIT
        sed -e "s|__VALKEY_TAG__|${VALKEY_TAG}|g" \
            -e "s|__EXPORTER_TAG__|${EXPORTER_TAG}|g" \
            -e "s|__SECRET_NAME__|${VALKEY_SECRET_NAME}|g" \
            -e "s|__TLS_ENABLED__|${TLS_ENABLED}|g" \
            -e "s|__TLS_EXISTING_SECRET__|${tls_existing_secret}|g" \
            templates/valkey.demo.values.yml >"${values_file}"
        helm upgrade --install valkey-standalone "${VALKEY_HELM_REPO_NAME}/valkey" \
            --version "${VALKEY_CHART_VERSION}" \
            --namespace "${NAMESPACE}" \
            --values "${values_file}"
        apply_pod_monitoring
        echo
        echo "Deployed standalone Valkey ('valkey-standalone', ${VALKEY_IMAGE}, tls=${TLS_ENABLED}). Watch progress with:"
        echo "  kubectl get pods -n ${NAMESPACE} -w"
        ;;
    *)
        echo "Unknown topology '${topology}'." >&2
        usage
        ;;
    esac
    ;;
scale)
    require_context
    target="${2:-}"
    force="${3:-}"
    [ -n "${target}" ] || usage
    if ! [[ "${target}" =~ ^[0-9]+$ ]]; then
        echo "ERROR: shard count must be an integer, got '${target}'." >&2
        exit 1
    fi
    if [ "${target}" -lt 3 ]; then
        echo "ERROR: Valkey Cluster requires at least 3 primary shards for quorum." >&2
        exit 1
    fi
    if ! kubectl get valkeycluster cluster --namespace "${NAMESPACE}" >/dev/null 2>&1; then
        echo "ERROR: ValkeyCluster 'cluster' not found in namespace '${NAMESPACE}' (only cluster mode supports shard scaling)." >&2
        exit 1
    fi

    live_shards="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" -o jsonpath='{.spec.shards}')"
    replicas="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" -o jsonpath='{.spec.replicasPerShard}')"
    replicas="${replicas:-1}"
    state="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" -o jsonpath='{.status.state}')"

    if [ "${target}" -eq "${live_shards}" ]; then
        echo "ValkeyCluster 'cluster' already has shards=${target}."
        exit 0
    fi
    if [ "${state}" != "Ready" ] && [ "${force}" != "--force" ]; then
        echo "ERROR: ValkeyCluster state is '${state:-unknown}' (expected Ready). Wait for convergence or pass --force." >&2
        exit 1
    fi

    # Check live cluster for open migrating/importing slots and memory headroom on scale-in.
    pod="$(first_cluster_pod)"
    if [ -n "${pod}" ]; then
        open_slots="$(valkey_exec_cluster "${pod}" CLUSTER NODES | awk '{for(i=9;i<=NF;i++) if($i~/^\[/) c++} END{print c+0}')"
        if [ "${open_slots}" -gt 0 ] && [ "${force}" != "--force" ]; then
            echo "ERROR: cluster has ${open_slots} open migrating/importing slot entries. Wait until resharding completes." >&2
            exit 1
        fi
    fi

    if [ "${target}" -lt "${live_shards}" ]; then
        delta=$((live_shards - target))
        if [ "${delta}" -gt 1 ] && [ "${force}" != "--force" ]; then
            echo "ERROR: scale-in is restricted to 1 shard per step (${live_shards} -> $((live_shards - 1))) to avoid memory spikes during slot draining. Pass --force to override." >&2
            exit 1
        fi
        # Verify remaining shards have >= 30% headroom above total used_memory.
        total_used=0
        maxmem=0
        for p in $(kubectl get pods -n "${NAMESPACE}" -l valkey.io/cluster=cluster --field-selector=status.phase=Running -o jsonpath='{.items[*].metadata.name}'); do
            role="$(valkey_exec_cluster "${p}" INFO replication | awk -F: '/^role:/{gsub(/\r/,"",$2); print $2}')"
            if [ "${role}" = "master" ]; then
                u="$(valkey_exec_cluster "${p}" INFO memory | awk -F: '/^used_memory:/{gsub(/\r/,"",$2); print $2}')"
                m="$(valkey_exec_cluster "${p}" INFO memory | awk -F: '/^maxmemory:/{gsub(/\r/,"",$2); print $2}')"
                total_used=$((total_used + ${u:-0}))
                [ "${m:-0}" -gt 0 ] && maxmem="${m}"
            fi
        done
        if [ "${maxmem}" -gt 0 ]; then
            safe_budget=$((target * maxmem * 70 / 100))
            if [ "${total_used}" -gt "${safe_budget}" ] && [ "${force}" != "--force" ]; then
                echo "ERROR: total primary used_memory (${total_used} B) exceeds 70% of target capacity (${safe_budget} B across ${target} shards). Refusing scale-in to prevent OOM." >&2
                exit 1
            fi
        fi
    fi

    require_capacity "$((target * (1 + replicas)))" "ValkeyCluster (${target} shards x $((1 + replicas)) pods)"
    kubectl patch valkeycluster cluster \
        --namespace "${NAMESPACE}" \
        --type merge \
        --patch "{\"spec\":{\"shards\":${target}}}"
    echo "shards set to ${target} (was ${live_shards}). The official valkey-operator will rebalance slots via Valkey 9 CLUSTER MIGRATESLOTS."
    echo "Watch convergence: kubectl get valkeycluster,valkeynode,pods -n ${NAMESPACE} -w"
    echo "Verify placement after Ready: $0 verify-topology"
    ;;
verify-topology)
    require_context
    verify_topology
    ;;
alerts)
    require_context
    ensure_namespace
    sed -e "s|__NAMESPACE__|${NAMESPACE}|g" \
        templates/alerts.rules.yml | kubectl apply -f -
    echo "Applied GMP alerting rules 'valkey-slo-alerts' in namespace '${NAMESPACE}'."
    ;;
status)
    require_context
    kubectl get valkeycluster,valkeynode --namespace "${NAMESPACE}" 2>/dev/null || true
    echo
    helm list --namespace "${NAMESPACE}" 2>/dev/null || true
    echo
    kubectl get pods,svc,pdb,networkpolicy,pvc --namespace "${NAMESPACE}" -o wide
    ;;
password)
    require_context
    key="${2:-default}"
    case "${key}" in
    default | sentinel) ;;
    *)
        echo "ERROR: password key must be 'default' or 'sentinel', got '${key}'." >&2
        exit 1
        ;;
    esac
    kubectl get secret "${VALKEY_SECRET_NAME}" \
        --namespace "${NAMESPACE}" \
        -o "jsonpath={.data.${key}}" | base64 -d
    echo
    ;;
clean)
    require_context
    echo "Removing Valkey workloads in namespace '${NAMESPACE}'..."
    kubectl delete valkeycluster --all --namespace "${NAMESPACE}" --ignore-not-found
    helm uninstall valkey-sentinel --namespace "${NAMESPACE}" 2>/dev/null || true
    helm uninstall valkey-standalone --namespace "${NAMESPACE}" 2>/dev/null || true
    kubectl delete networkpolicy valkey-cluster-netpol --namespace "${NAMESPACE}" --ignore-not-found
    kubectl delete podmonitoring valkey-metrics --namespace "${NAMESPACE}" --ignore-not-found 2>/dev/null || true
    kubectl delete rules valkey-slo-alerts --namespace "${NAMESPACE}" --ignore-not-found 2>/dev/null || true

    if [ "${2:-}" = "--purge" ]; then
        echo "Waiting for Valkey pods to terminate before purging PVCs..."
        kubectl wait pod --namespace "${NAMESPACE}" -l valkey.io/cluster=cluster --for=delete --timeout=180s 2>/dev/null || true
        kubectl wait pod --namespace "${NAMESPACE}" -l app.kubernetes.io/name=valkey --for=delete --timeout=180s 2>/dev/null || true
        echo "Purging backup/restore Jobs, stress Jobs/ConfigMaps, PVCs, and secret (DATA LOSS)..."
        kubectl delete cronjob valkey-backup --namespace "${NAMESPACE}" --ignore-not-found
        kubectl delete job -l app.kubernetes.io/name=valkey-backup --namespace "${NAMESPACE}" --ignore-not-found
        kubectl delete job -l app.kubernetes.io/name=valkey-restore --namespace "${NAMESPACE}" --ignore-not-found
        kubectl delete job,configmap -l app=redis-stress --namespace "${NAMESPACE}" --ignore-not-found
        kubectl delete pvc --all --namespace "${NAMESPACE}" --ignore-not-found
        kubectl delete secret "${VALKEY_SECRET_NAME}" --namespace "${NAMESPACE}" --ignore-not-found

        released="$(kubectl get pv -o jsonpath='{range .items[?(@.status.phase=="Released")]}{.metadata.name}{" -> "}{.spec.csi.volumeHandle}{"\n"}{end}' 2>/dev/null || true)"
        if [ -n "${released}" ]; then
            echo
            echo "NOTE: StorageClass 'valkey-hyperdisk-retain' keeps underlying GCE disks after PVC deletion."
            echo "Released PVs (delete disks with 'gcloud compute disks delete' once data is no longer needed):"
            printf '%s\n' "${released}"
        fi
    fi
    ;;
*)
    usage
    ;;
esac
