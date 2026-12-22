# shellcheck shell=bash
# shellcheck disable=SC2034 # shared config sourced by bin/*.sh and stress/run.sh
# Shared configuration for all scripts. Override any value via environment
# variables, e.g. REGION=europe-west1 ./bin/gke.sh create

PROJECT_ID="${PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-$(gcloud config get-value project 2>/dev/null)}}"
REGION="${REGION:-us-central1}"
ZONE="${ZONE:-${REGION}-a}"
# Optional comma-separated zones for regional clusters (e.g. us-central1-a,us-central1-b,us-central1-c
# to avoid zones without C4 capacity). Leave empty to let GKE select 3 zones.
NODE_LOCATIONS="${NODE_LOCATIONS:-}"

# Deployment profile (export PROFILE=demo for every command that targets the
# demo cluster: create, status, scale, clean):
#   prod (default) : regional (3 zones, CA 2..6 nodes/zone), c4-standard-4, hyperdisk-balanced
#   demo           : single-zone, e2-standard-4, pd-balanced (low cost, functional testing)
PROFILE="${PROFILE:-prod}"

case "${PROFILE}" in
prod | demo) ;;
*)
    echo "ERROR: PROFILE must be 'prod' or 'demo', got '${PROFILE}'." >&2
    exit 1
    ;;
esac

if [ "${PROFILE}" = "demo" ]; then
    CLUSTER_NAME="${CLUSTER_NAME:-valkey-demo}"
    LOCATION="${ZONE}"
    LOCATION_FLAG="--zone=${ZONE}"
    MACHINE_TYPE="${MACHINE_TYPE:-e2-standard-4}"
    DISK_TYPE="${DISK_TYPE:-pd-balanced}"
    NUM_NODES="${NUM_NODES:-1}"
    MIN_NODES="${MIN_NODES:-1}"
    MAX_NODES="${MAX_NODES:-2}"
    PRIVATE_NODES="${PRIVATE_NODES:-false}"
    OPERATOR_REPLICAS="${OPERATOR_REPLICAS:-1}"
    OPERATOR_PDB="${OPERATOR_PDB:-false}"
    STRESS_CPU="${STRESS_CPU:-1}"
    STRESS_MEMORY="${STRESS_MEMORY:-1Gi}"
else
    CLUSTER_NAME="${CLUSTER_NAME:-valkey-gke}"
    LOCATION="${REGION}"
    LOCATION_FLAG="--region=${REGION}"
    MACHINE_TYPE="${MACHINE_TYPE:-c4-standard-4}"
    DISK_TYPE="${DISK_TYPE:-hyperdisk-balanced}"
    NUM_NODES="${NUM_NODES:-2}" # per zone (regional = 3 zones, 6 nodes initial)
    MIN_NODES="${MIN_NODES:-2}" # per zone Cluster Autoscaler floor
    MAX_NODES="${MAX_NODES:-6}" # per zone Cluster Autoscaler ceiling (18 nodes = up to 9 shards)
    PRIVATE_NODES="${PRIVATE_NODES:-true}"
    OPERATOR_REPLICAS="${OPERATOR_REPLICAS:-2}"
    OPERATOR_PDB="${OPERATOR_PDB:-true}"
    STRESS_CPU="${STRESS_CPU:-3}"
    STRESS_MEMORY="${STRESS_MEMORY:-2Gi}"
fi

# Node pools. gke.sh create makes VALKEY_POOL; gke.sh stress-pool create adds a
# single tainted node in ${ZONE} so the stress load generator never shares CPU
# with a Valkey pod (and Valkey pods never land on it).
VALKEY_POOL="${VALKEY_POOL:-default-pool}"
STRESS_POOL="${STRESS_POOL:-valkey-stress}"
STRESS_MACHINE_TYPE="${STRESS_MACHINE_TYPE:-${MACHINE_TYPE}}"
STRESS_TAINT_KEY="${STRESS_TAINT_KEY:-dedicated}"
STRESS_TAINT_VALUE="${STRESS_TAINT_VALUE:-${STRESS_POOL}}"
STRESS_TAINT="${STRESS_TAINT_KEY}=${STRESS_TAINT_VALUE}:NoSchedule"

# GKE release channel & maintenance window (off-peak weekly 4h window).
GKE_RELEASE_CHANNEL="${GKE_RELEASE_CHANNEL:-regular}"
MAINT_WINDOW_START="${MAINT_WINDOW_START:-2026-01-04T06:00:00Z}"
MAINT_WINDOW_END="${MAINT_WINDOW_END:-2026-01-04T10:00:00Z}"
MAINT_WINDOW_RECURRENCE="${MAINT_WINDOW_RECURRENCE:-FREQ=WEEKLY;BYDAY=SU}"

# Official Valkey versions and Helm charts (https://valkey.io/valkey-helm/).
VALKEY_HELM_REPO_NAME="valkey"
VALKEY_HELM_REPO_URL="https://valkey.io/valkey-helm/"
OPERATOR_CHART_VERSION="${OPERATOR_CHART_VERSION:-0.10.1}" # appVersion v0.10.0
VALKEY_CHART_VERSION="${VALKEY_CHART_VERSION:-1.1.1}"      # appVersion 9.2.2
VALKEY_TAG="${VALKEY_TAG:-9.2.2}"
VALKEY_IMAGE="${VALKEY_IMAGE:-valkey/valkey:${VALKEY_TAG}}"
VALKEY_ALPINE_IMAGE="${VALKEY_ALPINE_IMAGE:-valkey/valkey:${VALKEY_TAG}-alpine}"
EXPORTER_TAG="${EXPORTER_TAG:-v1.88.0}"
EXPORTER_IMAGE="${EXPORTER_IMAGE:-ghcr.io/oliver006/redis_exporter:${EXPORTER_TAG}}"

# Kubernetes namespaces and secrets.
NAMESPACE="${NAMESPACE:-valkey}"
OPERATOR_NAMESPACE="${OPERATOR_NAMESPACE:-valkey-operator-system}"
VALKEY_SECRET_NAME="${VALKEY_SECRET_NAME:-valkey-secret}"

# Backups (GCS via Workload Identity).
GCS_BUCKET="${GCS_BUCKET:-${PROJECT_ID}-valkey-backups}"
BACKUP_GSA_NAME="${BACKUP_GSA_NAME:-valkey-backup}"
BACKUP_KSA_NAME="${BACKUP_KSA_NAME:-valkey-backup}"
BACKUP_STAGING_SIZE="${BACKUP_STAGING_SIZE:-64Gi}"
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-30}"

if [ -z "${PROJECT_ID}" ] || [ "${PROJECT_ID}" = "(unset)" ]; then
    echo "ERROR: PROJECT_ID is not set and no default gcloud project configured." >&2
    echo "Run: gcloud config set project <your-project>  (or export PROJECT_ID)" >&2
    exit 1
fi

# Verify kubectl is pointing at the cluster selected by PROJECT_ID/PROFILE so
# commands like `clean --purge` or `stress run` can never accidentally hit prod
# when demo was intended (or vice versa). Set SKIP_CONTEXT_CHECK=1 to bypass.
require_context() {
    if [ "${SKIP_CONTEXT_CHECK:-0}" = "1" ]; then
        return 0
    fi
    local expected actual
    expected="gke_${PROJECT_ID}_${LOCATION}_${CLUSTER_NAME}"
    actual="$(kubectl config current-context 2>/dev/null || true)"
    if [ "${actual}" != "${expected}" ]; then
        echo "ERROR: kubectl context mismatch." >&2
        echo "  current : ${actual:-<none>}" >&2
        echo "  expected: ${expected} (PROFILE=${PROFILE})" >&2
        echo "Switch context with:" >&2
        if [ "${PRIVATE_NODES}" = "true" ]; then
            echo "  gcloud container clusters get-credentials ${CLUSTER_NAME} --project ${PROJECT_ID} ${LOCATION_FLAG} --dns-endpoint" >&2
        else
            echo "  gcloud container clusters get-credentials ${CLUSTER_NAME} --project ${PROJECT_ID} ${LOCATION_FLAG}" >&2
        fi
        exit 1
    fi
}
