#!/usr/bin/env bash
# redis-stress runner:
#   build            build the image with Cloud Build and push to Artifact Registry
#   run [config]     run the stress Job in-cluster and copy the report to stress/reports/<ts>/
#   clean            delete leftover stress Jobs and ConfigMaps
set -euo pipefail

cd "$(dirname "$0")/.."
source bin/config.sh

AR_REPO="${AR_REPO:-valkey-on-gke}"
IMAGE_FILE="stress/.image"
HOLD_SECONDS="${HOLD_SECONDS:-600}"
DEADLINE_SECONDS="${DEADLINE_SECONDS:-$((3600 + HOLD_SECONDS))}"

usage() {
    echo "Usage: $0 {build|run [config.yaml]|clean}"
    exit 1
}

wait_for_pod_running() {
    local pod="$1"
    local deadline=$(($(date +%s) + 600))
    while [ "$(date +%s)" -lt "${deadline}" ]; do
        local phase wait_reason
        phase="$(kubectl get pod "${pod}" --namespace "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        case "${phase}" in
        Running | Succeeded)
            return 0
            ;;
        Failed)
            echo "ERROR: pod ${pod} entered Failed phase before streaming logs." >&2
            kubectl logs --namespace "${NAMESPACE}" "${pod}" 2>/dev/null || true
            return 1
            ;;
        esac
        wait_reason="$(kubectl get pod "${pod}" --namespace "${NAMESPACE}" \
            -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)"
        case "${wait_reason}" in
        ImagePullBackOff | ErrImagePull | CreateContainerConfigError | InvalidImageName)
            echo "ERROR: pod ${pod} stuck in ${wait_reason}." >&2
            kubectl describe pod "${pod}" --namespace "${NAMESPACE}" | tail -n 20 >&2
            return 1
            ;;
        esac
        sleep 2
    done
    echo "ERROR: timed out waiting for pod ${pod} to start." >&2
    return 1
}

case "${1:-}" in
build)
    host="${REGION}-docker.pkg.dev"
    gcloud artifacts repositories describe "${AR_REPO}" \
        --project "${PROJECT_ID}" --location "${REGION}" >/dev/null 2>&1 ||
        gcloud artifacts repositories create "${AR_REPO}" \
            --project "${PROJECT_ID}" --location "${REGION}" --repository-format docker
    tag="$(git rev-parse --short HEAD 2>/dev/null || date +%Y%m%d%H%M%S)"
    [ -z "$(git status --porcelain -- stress 2>/dev/null)" ] || tag="${tag}-dirty-$(date +%H%M%S)"
    image="${host}/${PROJECT_ID}/${AR_REPO}/redis-stress:${tag}"
    gcloud builds submit stress --project "${PROJECT_ID}" --tag "${image}"
    echo "${image}" >"${IMAGE_FILE}"
    echo "Built ${image}"
    ;;
run)
    require_context
    config="${2:-stress/config.yaml}"
    [ -f "${config}" ] || {
        echo "ERROR: config file '${config}' not found" >&2
        exit 1
    }
    image="${IMAGE:-$(cat "${IMAGE_FILE}" 2>/dev/null || true)}"
    [ -n "${image}" ] || {
        echo "ERROR: no image. Run '$0 build' first or export IMAGE=<ref>" >&2
        exit 1
    }

    # Placement: the Job pins itself to the dedicated stress node. Only the
    # single-node demo cluster may run without it (sharing the Valkey node).
    stress_nodes="$(kubectl get nodes -l "cloud.google.com/gke-nodepool=${STRESS_POOL}" -o name)"
    if [ -n "${stress_nodes}" ]; then
        placement_sed='/# stress-pool:/d'
    elif [ "${PROFILE}" = "demo" ]; then
        echo "NOTE: no '${STRESS_POOL}' node pool; the load generator shares the node with Valkey."
        placement_sed='/# stress-pool:begin/,/# stress-pool:end/d'
    else
        echo "ERROR: no '${STRESS_POOL}' node pool. The load generator would share CPU with a Valkey pod." >&2
        echo "Create it first: ./bin/gke.sh stress-pool create" >&2
        exit 1
    fi

    ts="$(date +%Y%m%d-%H%M%S)"
    job="redis-stress-${ts}"
    dest="stress/reports/${ts}"
    mkdir -p "${dest}"
    cp "${config}" "${dest}/config.yaml"

    # Auto-enable TLS in the ephemeral job ConfigMap when TLS_ENABLED=true or
    # when the live ValkeyCluster has TLS configured (without editing the source file).
    live_tls=""
    if [ "${TLS_ENABLED}" = "true" ]; then
        live_tls="true"
    elif [ -n "$(kubectl get valkeycluster cluster -n "${NAMESPACE}" -o jsonpath='{.spec.networking.tls.certificates.server.secretName}' 2>/dev/null || true)" ]; then
        live_tls="true"
    elif kubectl get statefulset valkey-sentinel -n "${NAMESPACE}" -o jsonpath='{.spec.template.spec.volumes[*].name}' 2>/dev/null | grep -qE '(^|[[:space:]])([^[:space:]]*-)?tls([[:space:]]|$)'; then
        live_tls="true"
    elif kubectl get deployment valkey-standalone -n "${NAMESPACE}" -o jsonpath='{.spec.template.spec.volumes[*].name}' 2>/dev/null | grep -qE '(^|[[:space:]])([^[:space:]]*-)?tls([[:space:]]|$)'; then
        live_tls="true"
    fi
    if [ "${live_tls}" = "true" ]; then
        tmp_cfg="$(mktemp)"
        awk '
          /^target:[[:space:]]*(#.*)?$/ { in_target=1; print; next }
          in_target && /^[^[:space:]#]/ {
            if (!saw_tls) print "  tls: true"
            if (!saw_ca)  print "  tls_ca_cert: /tls/ca.crt"
            in_target=0
          }
          in_target && /^[[:space:]]+tls:[[:space:]]/ {
            print "  tls: true"
            saw_tls=1
            next
          }
          in_target && /^[[:space:]]+tls_ca_cert:[[:space:]]/ {
            saw_ca=1
          }
          { print }
          END {
            if (in_target) {
              if (!saw_tls) print "  tls: true"
              if (!saw_ca)  print "  tls_ca_cert: /tls/ca.crt"
            }
          }
        ' "${dest}/config.yaml" >"${tmp_cfg}"
        mv "${tmp_cfg}" "${dest}/config.yaml"
        echo "NOTE: TLS active on target; enabled tls=true with /tls/ca.crt in job config."
    fi

    logs_pid=""
    tail_pid=""
    cleanup() {
        # shellcheck disable=SC2086 # empty pids must vanish, not become ""
        kill ${logs_pid} ${tail_pid} 2>/dev/null || true
        kubectl delete job "${job}" --namespace "${NAMESPACE}" --wait=false --ignore-not-found >/dev/null 2>&1 || true
        kubectl delete configmap "${job}" --namespace "${NAMESPACE}" --ignore-not-found >/dev/null 2>&1 || true
    }
    trap cleanup EXIT

    kubectl create configmap "${job}" --namespace "${NAMESPACE}" --from-file=config.yaml="${dest}/config.yaml"
    kubectl label configmap "${job}" --namespace "${NAMESPACE}" app=redis-stress
    sed -e "${placement_sed}" \
        -e "s|__STRESS_POOL__|${STRESS_POOL}|g" \
        -e "s|__STRESS_TAINT_KEY__|${STRESS_TAINT_KEY}|g" \
        -e "s|__STRESS_TAINT_VALUE__|${STRESS_TAINT_VALUE}|g" \
        -e "s|__STRESS_CPU__|${STRESS_CPU}|g" \
        -e "s|__STRESS_MEMORY__|${STRESS_MEMORY}|g" \
        -e "s|__JOB_NAME__|${job}|g" \
        -e "s|__NAMESPACE__|${NAMESPACE}|g" \
        -e "s|__IMAGE__|${image}|g" \
        -e "s|__HOLD__|${HOLD_SECONDS}|g" \
        -e "s|__DEADLINE__|${DEADLINE_SECONDS}|g" \
        -e "s|__SECRET_NAME__|${VALKEY_SECRET_NAME}|g" \
        -e "s|__TLS_SECRET_NAME__|${TLS_SECRET_NAME}|g" \
        -e "s|__CONFIGMAP__|${job}|g" \
        stress/k8s/job.yaml | kubectl apply -f -

    echo "Waiting for pod of job ${job}..."
    pod=""
    for _ in $(seq 1 60); do
        pod="$(kubectl get pod --namespace "${NAMESPACE}" -l "job-name=${job}" \
            -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
        [ -n "${pod}" ] && break
        sleep 2
    done
    [ -n "${pod}" ] || {
        echo "ERROR: pod for job ${job} did not appear" >&2
        exit 1
    }
    wait_for_pod_running "${pod}"

    echo "Streaming logs until the report is ready..."
    : >"${dest}/run.log"
    tail -n +1 -f "${dest}/run.log" &
    tail_pid=$!

    # Reconnect `kubectl logs -f` if the API server closes a long-lived stream
    # while the benchmark pod is still Running, so long tests are never killed.
    while true; do
        kubectl logs -f --namespace "${NAMESPACE}" "${pod}" >"${dest}/run.log" 2>&1 &
        logs_pid=$!
        while ! grep -qxE 'REPORT_READY|NO_REPORT' "${dest}/run.log" && kill -0 "${logs_pid}" 2>/dev/null; do
            sleep 2
        done
        if grep -qxE 'REPORT_READY|NO_REPORT' "${dest}/run.log"; then
            break
        fi
        wait "${logs_pid}" 2>/dev/null || true
        logs_pid=""
        phase="$(kubectl get pod "${pod}" --namespace "${NAMESPACE}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
        if [ "${phase}" != "Running" ]; then
            break
        fi
        echo "NOTE: log stream disconnected while pod is still Running; reattaching..." >&2
        sleep 2
    done

    sleep 1 # let tail print final lines
    # shellcheck disable=SC2086
    kill ${logs_pid} ${tail_pid} 2>/dev/null || true
    # shellcheck disable=SC2086
    wait ${logs_pid} ${tail_pid} 2>/dev/null || true
    logs_pid=""
    tail_pid=""

    rc="$(grep -oE '^EXIT_CODE=[0-9]+' "${dest}/run.log" | tail -n 1 | cut -d= -f2 || true)"

    if grep -qx 'NO_REPORT' "${dest}/run.log"; then
        echo "ERROR: redis-stress exited with code ${rc:-unknown} before writing a report; see ${dest}/run.log" >&2
        exit "${rc:-1}"
    fi
    if ! grep -qx 'REPORT_READY' "${dest}/run.log"; then
        echo "ERROR: pod exited before REPORT_READY (exit code ${rc:-unknown}); see ${dest}/run.log" >&2
        exit 1
    fi

    kubectl cp "${NAMESPACE}/${pod}:out/report.html" "${dest}/report.html"
    kubectl cp "${NAMESPACE}/${pod}:out/report.json" "${dest}/report.json"

    echo
    echo "Report: ${dest}/report.html (redis-stress exit code ${rc:-unknown})"
    [ "${rc:-1}" = "0" ] || exit 1
    ;;
clean)
    require_context
    kubectl delete job --namespace "${NAMESPACE}" -l app=redis-stress --ignore-not-found
    kubectl delete configmap --namespace "${NAMESPACE}" -l app=redis-stress --ignore-not-found
    ;;
*)
    usage
    ;;
esac
