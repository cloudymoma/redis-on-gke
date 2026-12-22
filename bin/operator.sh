#!/usr/bin/env bash
# Official valkey-io/valkey-operator lifecycle: install | upgrade | status | uninstall
set -euo pipefail

cd "$(dirname "$0")/.."
source bin/config.sh

CHART="${VALKEY_HELM_REPO_NAME}/valkey-operator"
RELEASE="valkey-operator"

usage() {
    echo "Usage: $0 {install|upgrade|status|uninstall}"
    exit 1
}

ensure_namespace() {
    kubectl get namespace "${NAMESPACE}" >/dev/null 2>&1 ||
        kubectl create namespace "${NAMESPACE}"
}

render_values() {
    local out="$1"
    sed -e "s|__OPERATOR_REPLICAS__|${OPERATOR_REPLICAS}|g" \
        -e "s|__OPERATOR_PDB__|${OPERATOR_PDB}|g" \
        -e "s|__NAMESPACE__|${NAMESPACE}|g" \
        -e "s|__VALKEY_IMAGE__|${VALKEY_IMAGE}|g" \
        -e "s|__EXPORTER_IMAGE__|${EXPORTER_IMAGE}|g" \
        templates/operator.values.yml >"${out}"
}

apply_crds() {
    local tmpdir
    tmpdir="$(mktemp -d)"
    # shellcheck disable=SC2064
    trap "rm -rf '${tmpdir}'" RETURN
    helm pull "${CHART}" --version "${OPERATOR_CHART_VERSION}" --untar --untardir "${tmpdir}"
    kubectl apply --server-side -f "${tmpdir}/valkey-operator/crds/"
}

case "${1:-}" in
install | upgrade)
    require_context
    # rbac.namespaced=true creates a RoleBinding in ${NAMESPACE}, so it must exist first.
    ensure_namespace

    helm repo add "${VALKEY_HELM_REPO_NAME}" "${VALKEY_HELM_REPO_URL}" --force-update
    helm repo update "${VALKEY_HELM_REPO_NAME}"

    # Helm does not upgrade CRDs automatically; apply CRDs explicitly on upgrade.
    if [ "${1}" = "upgrade" ]; then
        echo "Applying CRDs from ${CHART} ${OPERATOR_CHART_VERSION}..."
        apply_crds
    fi

    values_file="$(mktemp)"
    trap 'rm -f "${values_file}"' EXIT
    render_values "${values_file}"

    helm upgrade --install "${RELEASE}" "${CHART}" \
        --version "${OPERATOR_CHART_VERSION}" \
        --namespace "${OPERATOR_NAMESPACE}" \
        --create-namespace \
        --values "${values_file}" \
        --wait
    ;;
status)
    require_context
    helm status "${RELEASE}" --namespace "${OPERATOR_NAMESPACE}"
    echo
    kubectl get pods,pdb,networkpolicy --namespace "${OPERATOR_NAMESPACE}" -o wide
    ;;
uninstall)
    require_context
    helm uninstall "${RELEASE}" --namespace "${OPERATOR_NAMESPACE}"
    ;;
*)
    usage
    ;;
esac
