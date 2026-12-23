#!/usr/bin/env bash
# GKE cluster lifecycle: create [demo] | scale <num-nodes> [--yes] | stress-pool <create|delete> | status | clean
set -euo pipefail

cd "$(dirname "$0")/.."
source bin/config.sh

ROUTER_NAME="${CLUSTER_NAME}-router"
NAT_NAME="${CLUSTER_NAME}-nat"

usage() {
    echo "Usage: $0 {create [demo]|scale <num-nodes> [--yes]|stress-pool <create|delete>|status|clean}"
    echo "  'create demo' is shorthand for PROFILE=demo; export PROFILE=demo for"
    echo "  scale/status/clean against the demo cluster."
    echo "  Export SINGLE_ZONE=true to pin all prod pools into ${ZONE} (regional HA control plane)."
    exit 1
}

ensure_cloud_nat() {
    echo "Ensuring Cloud Router '${ROUTER_NAME}' and Cloud NAT '${NAT_NAME}' in ${REGION} (network: ${NETWORK}) for private nodes..."
    if ! gcloud compute routers describe "${ROUTER_NAME}" \
        --project "${PROJECT_ID}" --region "${REGION}" >/dev/null 2>&1; then
        gcloud compute routers create "${ROUTER_NAME}" \
            --project "${PROJECT_ID}" \
            --region "${REGION}" \
            --network "${NETWORK}"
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
        --network "${NETWORK}"
        --release-channel "${GKE_RELEASE_CHANNEL}"
        --enable-ip-alias
        --enable-dataplane-v2
        --enable-managed-prometheus
        --workload-pool="${PROJECT_ID}.svc.id.goog"
        --system-config-from-file templates/gke.system-pool-config.yml
        --max-surge-upgrade 1
        --max-unavailable-upgrade 0
        --maintenance-window-start "${MAINT_WINDOW_START}"
        --maintenance-window-end "${MAINT_WINDOW_END}"
        --maintenance-window-recurrence "${MAINT_WINDOW_RECURRENCE}"
    )
    if [ -n "${SUBNETWORK}" ]; then
        create_args+=(--subnetwork "${SUBNETWORK}")
    fi
    if [ -n "${NODE_SERVICE_ACCOUNT}" ]; then
        create_args+=(--service-account "${NODE_SERVICE_ACCOUNT}")
    fi

    if [ "${PROFILE}" = "prod" ]; then
        # Initial default-pool is the lightweight system pool (kube-dns, GMP,
        # valkey-operator, cert-manager, Sentinel quorum, backup/restore Jobs).
        create_args+=(
            --num-nodes "${SYSTEM_NUM_NODES}"
            --machine-type "${SYSTEM_MACHINE_TYPE}"
            --disk-type "${SYSTEM_DISK_TYPE}"
            --disk-size "${SYSTEM_DISK_SIZE}"
            --enable-autoscaling
            --min-nodes "${SYSTEM_NUM_NODES}"
            --max-nodes "$((SYSTEM_NUM_NODES + 2))"
            --location-policy BALANCED
        )
        if [ -n "${NODE_LOCATIONS}" ]; then
            create_args+=(--node-locations "${NODE_LOCATIONS}")
        fi
    else
        create_args+=(
            --num-nodes "${NUM_NODES}"
            --machine-type "${MACHINE_TYPE}"
            --disk-type "${DISK_TYPE}"
            --disk-size 100
        )
    fi

    cred_args=(--project "${PROJECT_ID}" "${LOCATION_FLAG}")
    if [ "${PRIVATE_NODES}" = "true" ]; then
        if [ "${CREATE_CLOUD_NAT}" = "true" ]; then
            ensure_cloud_nat
        fi
        create_args+=(--enable-private-nodes --enable-dns-access)
        cred_args+=(--dns-endpoint)
    fi

    echo "Creating GKE cluster '${CLUSTER_NAME}' in ${LOCATION} (profile: ${PROFILE}, network: ${NETWORK}, single-zone: ${SINGLE_ZONE}, zones: ${NODE_LOCATIONS:-auto-3az}, channel: ${GKE_RELEASE_CHANNEL}, private-nodes: ${PRIVATE_NODES})..."
    gcloud container clusters create "${CLUSTER_NAME}" "${create_args[@]}"

    if [ "${PROFILE}" = "prod" ]; then
        pool_args=(
            --project "${PROJECT_ID}"
            "${LOCATION_FLAG}"
            --cluster "${CLUSTER_NAME}"
            --num-nodes "${NUM_NODES}"
            --machine-type "${MACHINE_TYPE}"
            --disk-type "${DISK_TYPE}"
            --disk-size 100
            --system-config-from-file templates/gke.node-system-config.yml
            --node-labels "${VALKEY_NODE_LABEL_KEY}=${VALKEY_NODE_LABEL_VALUE}"
            --node-taints "${VALKEY_TAINT}"
            --enable-autoscaling
            --min-nodes "${MIN_NODES}"
            --max-nodes "${MAX_NODES}"
            --location-policy BALANCED
            --max-surge-upgrade 1
            --max-unavailable-upgrade 0
        )
        if [ -n "${NODE_LOCATIONS}" ]; then
            pool_args+=(--node-locations "${NODE_LOCATIONS}")
        fi
        if [ -n "${NODE_SERVICE_ACCOUNT}" ]; then
            pool_args+=(--service-account "${NODE_SERVICE_ACCOUNT}")
        fi
        echo "Creating dedicated tainted Valkey data pool '${VALKEY_POOL}' (${MACHINE_TYPE}, taint ${VALKEY_TAINT}, CA ${MIN_NODES}..${MAX_NODES}/zone)..."
        gcloud container node-pools create "${VALKEY_POOL}" "${pool_args[@]}"
    fi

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
        echo "WARNING: Manual GKE node-pool shrink on '${VALKEY_POOL}' (${cur_per_zone} -> ${target} per zone) deletes" >&2
        echo "arbitrary nodes concurrently and can evict active Valkey pods." >&2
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
        stress_args=(
            --project "${PROJECT_ID}"
            --cluster "${CLUSTER_NAME}"
            "${LOCATION_FLAG}"
            --node-locations "${ZONE}"
            --num-nodes 1
            --machine-type "${STRESS_MACHINE_TYPE}"
            --disk-type "${DISK_TYPE}"
            --disk-size 50
            --node-taints "${STRESS_TAINT}"
        )
        if [ -n "${NODE_SERVICE_ACCOUNT}" ]; then
            stress_args+=(--service-account "${NODE_SERVICE_ACCOUNT}")
        fi
        gcloud container node-pools create "${STRESS_POOL}" "${stress_args[@]}"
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
        --format='table(name,config.machineType,locations,initialNodeCount,autoscaling.enabled,autoscaling.minNodeCount,autoscaling.maxNodeCount,status)'
    ;;
clean)
    echo "Deleting GKE cluster '${CLUSTER_NAME}' in ${LOCATION} (project ${PROJECT_ID})."
    echo "This destroys all workloads and non-Retain disks provisioned by it."
    gcloud container clusters delete "${CLUSTER_NAME}" \
        --project "${PROJECT_ID}" "${LOCATION_FLAG}"
    if [ "${PRIVATE_NODES}" = "true" ] && [ "${CREATE_CLOUD_NAT}" = "true" ]; then
        cleanup_cloud_nat
    fi
    ;;
*)
    usage
    ;;
esac
