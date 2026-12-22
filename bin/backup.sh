#!/usr/bin/env bash
# GCS backups for Valkey Cluster via Workload Identity:
#   setup                 create hardened GCS bucket + GSA + Workload Identity binding
#   deploy                render and apply the nightly replica-first backup CronJob
#   run                   trigger an immediate backup job from the CronJob
#   status                show recent backup jobs and bucket contents
#   restore <gs-prefix>   inspect backup manifest and print verified restore procedure
set -euo pipefail

cd "$(dirname "$0")/.."
source bin/config.sh

GSA_EMAIL="${BACKUP_GSA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

usage() {
    echo "Usage: $0 {setup|deploy|run|status|restore <gs://bucket/prefix>}"
    exit 1
}

case "${1:-}" in
setup)
    require_context
    if ! gcloud storage buckets describe "gs://${GCS_BUCKET}" >/dev/null 2>&1; then
        gcloud storage buckets create "gs://${GCS_BUCKET}" \
            --project "${PROJECT_ID}" \
            --location "${REGION}" \
            --uniform-bucket-level-access \
            --public-access-prevention
    else
        gcloud storage buckets update "gs://${GCS_BUCKET}" \
            --uniform-bucket-level-access \
            --public-access-prevention
    fi

    lifecycle_file="$(mktemp)"
    trap 'rm -f "${lifecycle_file}"' EXIT
    cat >"${lifecycle_file}" <<EOF
{
  "rule": [
    {
      "action": {"type": "Delete"},
      "condition": {"age": ${BACKUP_RETENTION_DAYS}}
    }
  ]
}
EOF
    gcloud storage buckets update "gs://${GCS_BUCKET}" \
        --lifecycle-file="${lifecycle_file}"

    gcloud iam service-accounts describe "${GSA_EMAIL}" >/dev/null 2>&1 ||
        gcloud iam service-accounts create "${BACKUP_GSA_NAME}" \
            --project "${PROJECT_ID}" \
            --display-name "Valkey GCS backups (write-only)"

    # Least privilege: objectCreator allows uploading new RDB snapshots without
    # granting permission to delete or overwrite historical backups.
    gcloud storage buckets add-iam-policy-binding "gs://${GCS_BUCKET}" \
        --member "serviceAccount:${GSA_EMAIL}" \
        --role roles/storage.objectCreator

    kubectl get namespace "${NAMESPACE}" >/dev/null 2>&1 ||
        kubectl create namespace "${NAMESPACE}"
    kubectl get serviceaccount "${BACKUP_KSA_NAME}" -n "${NAMESPACE}" >/dev/null 2>&1 ||
        kubectl create serviceaccount "${BACKUP_KSA_NAME}" -n "${NAMESPACE}"

    gcloud iam service-accounts add-iam-policy-binding "${GSA_EMAIL}" \
        --project "${PROJECT_ID}" \
        --role roles/iam.workloadIdentityUser \
        --member "serviceAccount:${PROJECT_ID}.svc.id.goog[${NAMESPACE}/${BACKUP_KSA_NAME}]"
    kubectl annotate serviceaccount "${BACKUP_KSA_NAME}" -n "${NAMESPACE}" \
        --overwrite "iam.gke.io/gcp-service-account=${GSA_EMAIL}"
    echo "Backup prerequisites ready: gs://${GCS_BUCKET} (UBLA+PAP, ${BACKUP_RETENTION_DAYS}d retention) write-only for ${NAMESPACE}/${BACKUP_KSA_NAME}"
    ;;
deploy)
    require_context
    shards="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" \
        -o jsonpath='{.spec.shards}' 2>/dev/null || true)"
    if ! [[ "${shards}" =~ ^[1-9][0-9]*$ ]]; then
        echo "ERROR: ValkeyCluster 'cluster' not found (or invalid spec.shards) in namespace '${NAMESPACE}'." >&2
        echo "Deploy it first: ./bin/valkey.sh deploy cluster" >&2
        exit 1
    fi
    sed -e "s|__GCS_BUCKET__|${GCS_BUCKET}|g" \
        -e "s|__NAMESPACE__|${NAMESPACE}|g" \
        -e "s|__KSA_NAME__|${BACKUP_KSA_NAME}|g" \
        -e "s|__SECRET_NAME__|${VALKEY_SECRET_NAME}|g" \
        -e "s|__VALKEY_ALPINE_IMAGE__|${VALKEY_ALPINE_IMAGE}|g" \
        -e "s|__BACKUP_STAGING_SIZE__|${BACKUP_STAGING_SIZE}|g" \
        templates/backup.cronjob.yml | kubectl apply -f -
    echo "Deployed CronJob 'valkey-backup' (dynamic replica-first discovery, ${BACKUP_STAGING_SIZE} staging cap)."
    ;;
run)
    require_context
    kubectl create job --namespace "${NAMESPACE}" \
        --from=cronjob/valkey-backup "valkey-backup-manual-$(date +%s)"
    ;;
status)
    require_context
    kubectl get cronjob,job --namespace "${NAMESPACE}"
    echo
    if ! gcloud storage ls -r "gs://${GCS_BUCKET}" | tail -n 25; then
        echo "ERROR: cannot list gs://${GCS_BUCKET}. If it does not exist yet, run: ./bin/backup.sh setup" >&2
        exit 1
    fi
    ;;
restore)
    prefix="${2:-}"
    [ -n "${prefix}" ] || usage
    prefix="${prefix%/}"
    echo "=== Backup contents at ${prefix}/ ==="
    gcloud storage ls -l "${prefix}/"
    echo
    echo "=== Shard manifest ==="
    gcloud storage cat "${prefix}/manifest.txt" 2>/dev/null || echo "(no manifest.txt found)"
    echo
    echo "=== Verified Restore Procedure ==="
    echo "1. Download RDB files locally or into a restore pod:"
    echo "     gcloud storage cp '${prefix}/*.rdb' ./restore/"
    echo "2. Validate every RDB file before restoring:"
    echo "     for f in ./restore/*.rdb; do valkey-check-rdb \"\$f\"; done"
    echo "3. For a fresh target ValkeyCluster with matching shard count:"
    echo "   - Scale cluster to the target shard count and verify topology."
    echo "   - Copy each shard-i.rdb into the primary pod's /data/dump.rdb (with AOF temporarily disabled),"
    echo "     or replay keys into the live cluster via a cluster-aware RDB importer (e.g. RIOT / rdb-tools)."
    echo "   - Re-verify 16384 slots and key counts with: ./bin/valkey.sh verify-topology"
    ;;
*)
    usage
    ;;
esac
