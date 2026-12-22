# shellcheck shell=bash
# shellcheck disable=SC2034 # shared config sourced by bin/*.sh and stress/run.sh
# Shared configuration for all scripts. Override any value via environment
# variables, e.g. REGION=europe-west1 ./bin/gke.sh create
#                 SINGLE_ZONE=true ./bin/gke.sh create
#                 TLS_ENABLED=true ./bin/valkey.sh deploy cluster

PROJECT_ID="${PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-$(gcloud config get-value project 2>/dev/null)}}"
REGION="${REGION:-us-central1}"
ZONE="${ZONE:-${REGION}-a}"

# VPC & node identity overrides for enterprise projects where the 'default' VPC
# or default Compute Engine service account is disabled by Org Policy.
NETWORK="${NETWORK:-default}"
SUBNETWORK="${SUBNETWORK:-}"
NODE_SERVICE_ACCOUNT="${NODE_SERVICE_ACCOUNT:-}"
# Set CREATE_CLOUD_NAT=false if your custom VPC already provides Cloud NAT egress.
CREATE_CLOUD_NAT="${CREATE_CLOUD_NAT:-true}"
case "${CREATE_CLOUD_NAT}" in
true | false) ;;
*)
    echo "ERROR: CREATE_CLOUD_NAT must be 'true' or 'false', got '${CREATE_CLOUD_NAT}'." >&2
    exit 1
    ;;
esac

# Single-zone production mode (PROFILE=prod only):
#   false (default) : regional 3-AZ HA (primary & replica strictly in different AZs)
#   true            : regional HA control plane with all worker pools pinned to ${ZONE}
#                     (ultra-low same-AZ RTT & $0 cross-AZ traffic; 1 pod/node kept)
SINGLE_ZONE="${SINGLE_ZONE:-false}"
case "${SINGLE_ZONE}" in
true | false) ;;
*)
    echo "ERROR: SINGLE_ZONE must be 'true' or 'false', got '${SINGLE_ZONE}'." >&2
    exit 1
    ;;
esac

# Optional comma-separated zones for regional clusters (e.g. us-central1-a,us-central1-b,us-central1-c
# to avoid zones without C4 capacity). Defaults to ${ZONE} when SINGLE_ZONE=true.
if [ "${SINGLE_ZONE}" = "true" ]; then
    NODE_LOCATIONS="${NODE_LOCATIONS:-${ZONE}}"
else
    NODE_LOCATIONS="${NODE_LOCATIONS:-}"
fi

# Deployment profile (export PROFILE=demo for every command that targets the
# demo cluster: create, status, scale, clean):
#   prod (default) : regional control plane, dedicated system pool (e2) + tainted
#                    Valkey data pool (c4-standard-4, hyperdisk-balanced, CA)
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
    SYSTEM_POOL="${SYSTEM_POOL:-default-pool}"
    SYSTEM_MACHINE_TYPE="${SYSTEM_MACHINE_TYPE:-e2-standard-4}"
    SYSTEM_DISK_TYPE="${SYSTEM_DISK_TYPE:-pd-balanced}"
    SYSTEM_NUM_NODES="${SYSTEM_NUM_NODES:-1}"
    VALKEY_POOL="${VALKEY_POOL:-default-pool}"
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
    # Lightweight system pool runs kube-dns, GMP, valkey-operator, cert-manager,
    # Sentinel quorum pods, and backup/restore Jobs without occupying C4 nodes.
    SYSTEM_POOL="${SYSTEM_POOL:-default-pool}"
    SYSTEM_MACHINE_TYPE="${SYSTEM_MACHINE_TYPE:-e2-standard-2}"
    SYSTEM_DISK_TYPE="${SYSTEM_DISK_TYPE:-pd-balanced}"
    # 100 GiB gives headroom for BACKUP_STAGING_SIZE (64Gi emptyDir) + COS/images.
    SYSTEM_DISK_SIZE="${SYSTEM_DISK_SIZE:-100}"
    # Dedicated tainted C4 pool runs Valkey data pods exclusively.
    VALKEY_POOL="${VALKEY_POOL:-valkey-pool}"
    MACHINE_TYPE="${MACHINE_TYPE:-c4-standard-4}"
    DISK_TYPE="${DISK_TYPE:-hyperdisk-balanced}"
    if [ "${SINGLE_ZONE}" = "true" ]; then
        SYSTEM_NUM_NODES="${SYSTEM_NUM_NODES:-2}" # total in ${ZONE}
        NUM_NODES="${NUM_NODES:-6}"               # total in ${ZONE} (3 shards x 2 pods)
        MIN_NODES="${MIN_NODES:-6}"               # CA floor in ${ZONE}
        MAX_NODES="${MAX_NODES:-18}"              # CA ceiling in ${ZONE} (up to 9 shards)
    else
        SYSTEM_NUM_NODES="${SYSTEM_NUM_NODES:-1}" # per zone (3 zones = 3 system nodes)
        NUM_NODES="${NUM_NODES:-2}"               # per zone (3 zones = 6 C4 nodes)
        MIN_NODES="${MIN_NODES:-2}"               # per zone CA floor
        MAX_NODES="${MAX_NODES:-6}"               # per zone CA ceiling (18 nodes = up to 9 shards)
    fi
    PRIVATE_NODES="${PRIVATE_NODES:-true}"
    OPERATOR_REPLICAS="${OPERATOR_REPLICAS:-2}"
    OPERATOR_PDB="${OPERATOR_PDB:-true}"
    STRESS_CPU="${STRESS_CPU:-3}"
    STRESS_MEMORY="${STRESS_MEMORY:-2Gi}"
fi

# Dedicated Valkey data pool placement labels & taint (applied on prod profile).
VALKEY_NODE_LABEL_KEY="${VALKEY_NODE_LABEL_KEY:-workload}"
VALKEY_NODE_LABEL_VALUE="${VALKEY_NODE_LABEL_VALUE:-valkey}"
VALKEY_TAINT_KEY="${VALKEY_TAINT_KEY:-dedicated}"
VALKEY_TAINT_VALUE="${VALKEY_TAINT_VALUE:-valkey}"
VALKEY_TAINT="${VALKEY_TAINT_KEY}=${VALKEY_TAINT_VALUE}:NoSchedule"

# Dedicated load-generator pool (gke.sh stress-pool create).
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

# Configurable in-transit TLS (backed by cert-manager via bin/tls.sh or a BYO
# Kubernetes Secret containing ca.crt, tls.crt, and tls.key).
TLS_ENABLED="${TLS_ENABLED:-false}"
case "${TLS_ENABLED}" in
true | false) ;;
*)
    echo "ERROR: TLS_ENABLED must be 'true' or 'false', got '${TLS_ENABLED}'." >&2
    exit 1
    ;;
esac
TLS_SECRET_NAME="${TLS_SECRET_NAME:-valkey-tls}"
CERT_MANAGER_CHART="${CERT_MANAGER_CHART:-oci://quay.io/jetstack/charts/cert-manager}"
CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.22.0}"
CERT_MANAGER_NAMESPACE="${CERT_MANAGER_NAMESPACE:-cert-manager}"

# Kubernetes namespaces and secrets.
NAMESPACE="${NAMESPACE:-valkey}"
OPERATOR_NAMESPACE="${OPERATOR_NAMESPACE:-valkey-operator-system}"
VALKEY_SECRET_NAME="${VALKEY_SECRET_NAME:-valkey-secret}"

# Backups & restore (GCS via Workload Identity: separate write-only backup and
# read-only restore service accounts).
GCS_BUCKET="${GCS_BUCKET:-${PROJECT_ID}-valkey-backups}"
BACKUP_GSA_NAME="${BACKUP_GSA_NAME:-valkey-backup}"
BACKUP_KSA_NAME="${BACKUP_KSA_NAME:-valkey-backup}"
BACKUP_RESTORE_GSA_NAME="${BACKUP_RESTORE_GSA_NAME:-valkey-restore}"
BACKUP_RESTORE_KSA_NAME="${BACKUP_RESTORE_KSA_NAME:-valkey-restore}"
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
