#!/usr/bin/env bash
# GCS backups & cluster-aware restore for Valkey Cluster via Workload Identity:
#   setup                                   create hardened GCS bucket + write-only backup & read-only restore WI
#   deploy                                  render and apply the nightly replica-first backup CronJob
#   run                                     trigger an immediate backup job from the CronJob
#   status                                  show recent backup/restore jobs and bucket contents
#   restore <gs-prefix> [--apply] [--yes]   inspect manifest, or --apply to restore RDBs into live cluster
set -euo pipefail

cd "$(dirname "$0")/.."
source bin/config.sh

GSA_EMAIL="${BACKUP_GSA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
RESTORE_GSA_EMAIL="${BACKUP_RESTORE_GSA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"

usage() {
    echo "Usage: $0 {setup|deploy|run|status|restore <gs://bucket/prefix> [--apply] [--yes]}"
    exit 1
}

detect_cluster_tls() {
    if [ "${TLS_ENABLED}" = "true" ]; then
        echo "true"
        return
    fi
    local tls_secret
    tls_secret="$(kubectl get valkeycluster cluster -n "${NAMESPACE}" \
        -o jsonpath='{.spec.networking.tls.certificates.server.secretName}' 2>/dev/null || true)"
    if [ -n "${tls_secret}" ]; then
        echo "true"
    else
        echo "false"
    fi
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

    # 1. Write-only backup GSA/KSA (roles/storage.objectCreator — cannot read/overwrite/delete).
    gcloud iam service-accounts describe "${GSA_EMAIL}" >/dev/null 2>&1 ||
        gcloud iam service-accounts create "${BACKUP_GSA_NAME}" \
            --project "${PROJECT_ID}" \
            --display-name "Valkey GCS backups (write-only)"

    gcloud storage buckets add-iam-policy-binding "gs://${GCS_BUCKET}" \
        --member "serviceAccount:${GSA_EMAIL}" \
        --role roles/storage.objectCreator

    # 2. Separate read-only restore GSA/KSA (roles/storage.objectViewer — used only by restore Jobs).
    gcloud iam service-accounts describe "${RESTORE_GSA_EMAIL}" >/dev/null 2>&1 ||
        gcloud iam service-accounts create "${BACKUP_RESTORE_GSA_NAME}" \
            --project "${PROJECT_ID}" \
            --display-name "Valkey GCS restore (read-only)"

    gcloud storage buckets add-iam-policy-binding "gs://${GCS_BUCKET}" \
        --member "serviceAccount:${RESTORE_GSA_EMAIL}" \
        --role roles/storage.objectViewer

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

    kubectl get serviceaccount "${BACKUP_RESTORE_KSA_NAME}" -n "${NAMESPACE}" >/dev/null 2>&1 ||
        kubectl create serviceaccount "${BACKUP_RESTORE_KSA_NAME}" -n "${NAMESPACE}"
    gcloud iam service-accounts add-iam-policy-binding "${RESTORE_GSA_EMAIL}" \
        --project "${PROJECT_ID}" \
        --role roles/iam.workloadIdentityUser \
        --member "serviceAccount:${PROJECT_ID}.svc.id.goog[${NAMESPACE}/${BACKUP_RESTORE_KSA_NAME}]"
    kubectl annotate serviceaccount "${BACKUP_RESTORE_KSA_NAME}" -n "${NAMESPACE}" \
        --overwrite "iam.gke.io/gcp-service-account=${RESTORE_GSA_EMAIL}"

    echo "Backup/restore prerequisites ready: gs://${GCS_BUCKET} (UBLA+PAP, ${BACKUP_RETENTION_DAYS}d retention)"
    echo "  write-only backup : ${NAMESPACE}/${BACKUP_KSA_NAME} -> ${GSA_EMAIL}"
    echo "  read-only restore : ${NAMESPACE}/${BACKUP_RESTORE_KSA_NAME} -> ${RESTORE_GSA_EMAIL}"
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
    tls_active="$(detect_cluster_tls)"
    if [ "${tls_active}" = "true" ]; then
        tls_sed='/# tls:/d'
    else
        tls_sed='/# tls:begin/,/# tls:end/d'
    fi
    sed -e "${tls_sed}" \
        -e "s|__GCS_BUCKET__|${GCS_BUCKET}|g" \
        -e "s|__NAMESPACE__|${NAMESPACE}|g" \
        -e "s|__KSA_NAME__|${BACKUP_KSA_NAME}|g" \
        -e "s|__SECRET_NAME__|${VALKEY_SECRET_NAME}|g" \
        -e "s|__TLS_ENABLED__|${tls_active}|g" \
        -e "s|__TLS_SECRET_NAME__|${TLS_SECRET_NAME}|g" \
        -e "s|__VALKEY_ALPINE_IMAGE__|${VALKEY_ALPINE_IMAGE}|g" \
        -e "s|__BACKUP_STAGING_SIZE__|${BACKUP_STAGING_SIZE}|g" \
        templates/backup.cronjob.yml | kubectl apply -f -
    echo "Deployed CronJob 'valkey-backup' (dynamic replica-first discovery, tls=${tls_active}, ${BACKUP_STAGING_SIZE} staging cap)."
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
    apply="false"
    auto_yes="false"
    shift 2 || true
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --apply) apply="true" ;;
        --yes) auto_yes="true" ;;
        *)
            echo "Unknown option '$1'" >&2
            usage
            ;;
        esac
        shift
    done

    echo "=== Backup contents at ${prefix}/ ==="
    gcloud storage ls -l "${prefix}/"
    echo
    echo "=== Shard manifest ==="
    gcloud storage cat "${prefix}/manifest.txt" 2>/dev/null || echo "(no manifest.txt found)"

    if [ "${apply}" != "true" ]; then
        echo
        echo "=== Restore Options ==="
        echo "Automated cluster-aware restore (validates RDBs, replays all keys & TTLs into live ValkeyCluster):"
        echo "  $0 restore '${prefix}' --apply"
        echo
        echo "Manual verification commands:"
        echo "  gcloud storage cp '${prefix}/*.rdb' ./restore/"
        echo "  for f in ./restore/*.rdb; do valkey-check-rdb \"\$f\"; done"
        exit 0
    fi

    require_context
    if ! kubectl get valkeycluster cluster --namespace "${NAMESPACE}" >/dev/null 2>&1; then
        echo "ERROR: ValkeyCluster 'cluster' not found in namespace '${NAMESPACE}'." >&2
        exit 1
    fi
    if ! kubectl get serviceaccount "${BACKUP_RESTORE_KSA_NAME}" --namespace "${NAMESPACE}" >/dev/null 2>&1; then
        echo "ERROR: ServiceAccount '${NAMESPACE}/${BACKUP_RESTORE_KSA_NAME}' not found. Run: $0 setup" >&2
        exit 1
    fi

    if [ "${auto_yes}" != "true" ]; then
        echo
        echo "WARNING: Restoring '${prefix}/' will import and OVERWRITE matching keys in live ValkeyCluster '${NAMESPACE}/cluster'."
        printf "Type 'restore' to proceed: "
        read -r answer
        if [ "${answer}" != "restore" ]; then
            echo "Aborted."
            exit 1
        fi
    fi

    tls_active="$(detect_cluster_tls)"
    if [ "${tls_active}" = "true" ]; then
        tls_sed='/# tls:/d'
    else
        tls_sed='/# tls:begin/,/# tls:end/d'
    fi

    job="valkey-restore-$(date +%Y%m%d-%H%M%S)"
    echo
    echo "Launching restore Job '${job}' (tls=${tls_active})..."
    sed -e "${tls_sed}" \
        -e "s|__JOB_NAME__|${job}|g" \
        -e "s|__NAMESPACE__|${NAMESPACE}|g" \
        -e "s|__RESTORE_KSA_NAME__|${BACKUP_RESTORE_KSA_NAME}|g" \
        -e "s|__GCS_PREFIX__|${prefix}|g" \
        -e "s|__SECRET_NAME__|${VALKEY_SECRET_NAME}|g" \
        -e "s|__TLS_ENABLED__|${tls_active}|g" \
        -e "s|__TLS_SECRET_NAME__|${TLS_SECRET_NAME}|g" \
        -e "s|__VALKEY_ALPINE_IMAGE__|${VALKEY_ALPINE_IMAGE}|g" \
        -e "s|__BACKUP_STAGING_SIZE__|${BACKUP_STAGING_SIZE}|g" \
        templates/restore.job.yml | kubectl apply -f -

    pod=""
    for _ in $(seq 1 60); do
        pod="$(kubectl get pod --namespace "${NAMESPACE}" -l "job-name=${job}" \
            -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
        [ -n "${pod}" ] && break
        sleep 2
    done
    [ -n "${pod}" ] || { echo "ERROR: pod for restore job '${job}' did not appear." >&2; exit 1; }

    echo "Waiting for download initContainer on pod ${pod}..."
    kubectl wait --namespace "${NAMESPACE}" "pod/${pod}" \
        --for=jsonpath='{.status.initContainerStatuses[0].state.terminated.reason}=Completed' \
        --timeout=300s || {
            echo "ERROR: download initContainer failed:" >&2
            kubectl logs --namespace "${NAMESPACE}" "${pod}" -c download 2>/dev/null || true
            exit 1
        }
    kubectl logs --namespace "${NAMESPACE}" "${pod}" -c download

    echo "Streaming replay logs..."
    kubectl logs -f --namespace "${NAMESPACE}" "${pod}" -c replay || true

    if ! kubectl wait --for=condition=complete "job/${job}" --namespace "${NAMESPACE}" --timeout=60s; then
        echo "ERROR: restore job '${job}' did not complete cleanly." >&2
        kubectl describe job "${job}" --namespace "${NAMESPACE}" | tail -n 20 >&2
        exit 1
    fi

    echo
    echo "=== Post-restore topology & key verification ==="
    ./bin/valkey.sh verify-topology
    ;;
*)
    usage
    ;;
esac
