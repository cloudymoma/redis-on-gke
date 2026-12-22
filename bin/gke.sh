#!/usr/bin/env bash
# GKE cluster lifecycle: create [demo] | scale <num-nodes-per-zone> [--yes] | stress-pool <create|delete> | status | clean
set -euo pipefail

cd "$(dirname "$0")/.."
source bin/config.sh

ROUTER_NAME="${CLUSTER_NAME}-router"
NAT_NAME="${CLUSTER_NAME}-nat"

usage() {
    echo "Usage: $0 {create [demo]|scale <num-nodes> [--yes]|stress-pool <create|delete>|status|clean}"
    echo "  'create demo' is shorthand for PROFILE=demo; export PROFILE=demo for"
    echo "  scale/status/clean against the demo cluster."
    exit 1
}

ensure_cloud_nat() {
    echo "Ensuring Cloud Router '${ROUTER_NAME}' and Cloud NAT '${NAT_NAME}' in ${REGION} for private nodes..."
    if ! gcloud compute routers describe "${ROUTER_NAME}" \
        --project "${PROJECT_ID}" --region "${REGION}" >/dev/null 2>&1; then
        gcloud compute routers create "${ROUTER_NAME}" \
            --project "${PROJECT_ID}" \
            --region "${REGION}" \
            --network default
    fi
    if ! gcloud compute routers nats describe "${NAT_NAME}" \
        --project "${PROJECT_ID}" --region "${REGION}" --router "${ROUTER_NAME}" >/dev/null 2>&1; then
        gcloud compute routers nats create "${NAT_NAME}" \
            --project "${PROJECT_ID}" \
            --region "${REGION}" \
            --router "${ROUTER_NAME}" \
            --auto-allocate-nat-external-ips \
            --nat-all-subnet-ip-ranges
    fi
}

cleanup_cloud_nat() {
    if gcloud compute routers nats describe "${NAT_NAME}" \
        --project "${PROJECT_ID}" --region "${REGION}" --router "${ROUTER_NAME}" >/dev/null 2>&1; then
        gcloud compute routers nats delete "${NAT_NAME}" \
            --project "${PROJECT_ID}" --region "${REGION}" --router "${ROUTER_NAME}" --quiet
    fi
    if gcloud compute routers describe "${ROUTER_NAME}" \
        --project "${PROJECT_ID}" --region "${REGION}" >/dev/null 2>&1; then
        gcloud compute routers delete "${ROUTER_NAME}" \
            --project "${PROJECT_ID}" --region "${REGION}" --quiet
    fi
}

case "${1:-}" in
create)
    if [ "${2:-}" = "demo" ] && [ "${PROFILE}" != "demo" ]; then
        exec env PROFILE=demo "$0" create
    fi

    create_args=(
        --project "${PROJECT_ID}"
        "${LOCATION_FLAG}"
        --release-channel "${GKE_RELEASE_CHANNEL}"
        --num-nodes "${NUM_NODES}"
        --machine-type "${MACHINE_TYPE}"
        --disk-type "${DISK_TYPE}"
        --disk-size 100
        --enable-ip-alias
        --enable-dataplane-v2
        --enable-managed-prometheus
        --workload-pool="${PROJECT_ID}.svc.id.goog"
        --max-surge-upgrade 1
        --max-unavailable-upgrade 0
        --maintenance-window-start "${MAINT_WINDOW_START}"
        --maintenance-window-end "${MAINT_WINDOW_END}"
        --maintenance-window-recurrence "${MAINT_WINDOW_RECURRENCE}"
    )

    if [ "${PROFILE}" = "prod" ]; then
        create_args+=(
            --system-config-from-file templates/gke.node-system-config.yml
            --enable-autoscaling
            --min-nodes "${MIN_NODES}"
            --max-nodes "${MAX_NODES}"
            --location-policy BALANCED
        )
        if [ -n "${NODE_LOCATIONS}" ]; then
            create_args+=(--node-locations "${NODE_LOCATIONS}")
        fi
    fi

    cred_args=(--project "${PROJECT_ID}" "${LOCATION_FLAG}")
    if [ "${PRIVATE_NODES}" = "true" ]; then
        ensure_cloud_nat
        create_args+=(--enable-private-nodes --enable-dns-access)
        cred_args+=(--dns-endpoint)
    fi

    echo "Creating GKE cluster '${CLUSTER_NAME}' in ${LOCATION} (profile: ${PROFILE}, machine: ${MACHINE_TYPE}, channel: ${GKE_RELEASE_CHANNEL}, private-nodes: ${PRIVATE_NODES})..."
    gcloud container clusters create "${CLUSTER_NAME}" "${create_args[@]}"
    gcloud container clusters get-credentials "${CLUSTER_NAME}" "${cred_args[@]}"

    kubectl apply -f templates/storageclass.hyperdisk-retain.yml
    kubectl apply -f templates/storageclass.pd-balanced.yml
    ;;
scale)
    target="${2:-}"
    [ -n "${target}" ] || usage
    if ! [[ "${target}" =~ ^[1-9][0-9]*$ ]]; then
        echo "ERROR: node count must be a positive integer, got '${target}'." >&2
        exit 1
    fi

    cur_per_zone="$(gcloud container node-pools describe "${VALKEY_POOL}" \
        --project "${PROJECT_ID}" --cluster "${CLUSTER_NAME}" "${LOCATION_FLAG}" \
        --format='value(initialNodeCount)' 2>/dev/null || echo 0)"
    if [ "${target}" -lt "${cur_per_zone:-0}" ] && [ "${3:-}" != "--yes" ]; then
        echo "WARNING: Manual GKE node-pool shrink (${cur_per_zone} -> ${target} per zone) deletes" >&2
        echo "arbitrary nodes concurrently across zones and can evict active Valkey pods." >&2
        echo "Prefer letting Cluster Autoscaler reclaim empty nodes after './bin/valkey.sh scale'." >&2
        echo "Re-run with '--yes' if you are certain the excess nodes are empty:" >&2
        echo "  $0 scale ${target} --yes" >&2
        exit 1
    fi

    gcloud container clusters resize "${CLUSTER_NAME}" \
        --project "${PROJECT_ID}" \
        "${LOCATION_FLAG}" \
        --node-pool "${VALKEY_POOL}" \
        --num-nodes "${target}" \
        --quiet
    ;;
stress-pool)
    case "${2:-}" in
    create)
        echo "Creating node pool '${STRESS_POOL}': 1 x ${STRESS_MACHINE_TYPE} in ${ZONE}, taint ${STRESS_TAINT}..."
        # --node-locations pins one node total; without it a regional cluster
        # would provision --num-nodes per zone.
        gcloud container node-pools create "${STRESS_POOL}" \
            --project "${PROJECT_ID}" \
            --cluster "${CLUSTER_NAME}" \
            "${LOCATION_FLAG}" \
            --node-locations "${ZONE}" \
            --num-nodes 1 \
            --machine-type "${STRESS_MACHINE_TYPE}" \
            --disk-type "${DISK_TYPE}" \
            --disk-size 50 \
            --node-taints "${STRESS_TAINT}"
        ;;
    delete)
        gcloud container node-pools delete "${STRESS_POOL}" \
            --project "${PROJECT_ID}" \
            --cluster "${CLUSTER_NAME}" \
            "${LOCATION_FLAG}"
        ;;
    *)
        usage
        ;;
    esac
    ;;
status)
    gcloud container clusters describe "${CLUSTER_NAME}" \
        --project "${PROJECT_ID}" "${LOCATION_FLAG}" \
        --format='table(name,status,currentNodeCount,currentMasterVersion,location,networkConfig.datapathProvider)'
    echo
    gcloud container node-pools list \
        --project "${PROJECT_ID}" --cluster "${CLUSTER_NAME}" "${LOCATION_FLAG}" \
        --format='table(name,config.machineType,initialNodeCount,autoscaling.enabled,autoscaling.minNodeCount,autoscaling.maxNodeCount,status)'
    ;;
clean)
    echo "Deleting GKE cluster '${CLUSTER_NAME}' in ${LOCATION} (project ${PROJECT_ID})."
    echo "This destroys all workloads and non-Retain disks provisioned by it."
    gcloud container clusters delete "${CLUSTER_NAME}" \
        --project "${PROJECT_ID}" "${LOCATION_FLAG}"
    if [ "${PRIVATE_NODES}" = "true" ]; then
        cleanup_cloud_nat
    fi
    ;;
*)
    usage
    ;;
esac
