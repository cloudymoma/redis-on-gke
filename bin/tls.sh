#!/usr/bin/env bash
# Optional TLS certificate lifecycle via cert-manager:
#   install           install cert-manager (Helm OCI) onto the system pool
#   setup             create namespace CA Issuer + Valkey leaf Certificate (valkey-tls)
#   status            show cert-manager pods, Certificate status, and leaf cert SANs/expiry
#   uninstall [--all] remove Valkey PKI resources (--all also uninstalls cert-manager)
set -euo pipefail

cd "$(dirname "$0")/.."
source bin/config.sh

usage() {
    echo "Usage: $0 {install|setup|status|uninstall [--all]}"
    exit 1
}

ensure_namespace() {
    kubectl get namespace "${NAMESPACE}" >/dev/null 2>&1 ||
        kubectl create namespace "${NAMESPACE}"
}

case "${1:-}" in
install)
    require_context
    echo "Installing cert-manager ${CERT_MANAGER_VERSION} into '${CERT_MANAGER_NAMESPACE}'..."
    helm upgrade --install cert-manager "${CERT_MANAGER_CHART}" \
        --version "${CERT_MANAGER_VERSION}" \
        --namespace "${CERT_MANAGER_NAMESPACE}" \
        --create-namespace \
        --set crds.enabled=true \
        --wait
    echo "cert-manager ready. Next: $0 setup"
    ;;
setup)
    require_context
    if ! kubectl get crd certificates.cert-manager.io issuers.cert-manager.io >/dev/null 2>&1; then
        echo "ERROR: cert-manager CRDs not found. Install cert-manager first:" >&2
        echo "  $0 install" >&2
        exit 1
    fi
    ensure_namespace
    sed -e "s|__NAMESPACE__|${NAMESPACE}|g" \
        -e "s|__TLS_SECRET_NAME__|${TLS_SECRET_NAME}|g" \
        templates/tls.certificates.yml | kubectl apply -f -

    echo "Waiting for Certificate 'valkey-tls' in namespace '${NAMESPACE}' to be Ready..."
    kubectl wait --for=condition=Ready certificate/valkey-ca --namespace "${NAMESPACE}" --timeout=120s
    kubectl wait --for=condition=Ready certificate/valkey-tls --namespace "${NAMESPACE}" --timeout=120s

    for key in ca.crt tls.crt tls.key; do
        val="$(kubectl get secret "${TLS_SECRET_NAME}" -n "${NAMESPACE}" -o "jsonpath={.data.${key//./\\.}}" 2>/dev/null || true)"
        if [ -z "${val}" ]; then
            echo "ERROR: Secret '${TLS_SECRET_NAME}' is missing required key '${key}'." >&2
            exit 1
        fi
    done
    echo "TLS Secret '${NAMESPACE}/${TLS_SECRET_NAME}' ready (ca.crt, tls.crt, tls.key)."
    echo "Deploy with TLS enabled: TLS_ENABLED=true ./bin/valkey.sh deploy cluster"
    ;;
status)
    require_context
    kubectl get pods --namespace "${CERT_MANAGER_NAMESPACE}" 2>/dev/null || true
    echo
    kubectl get issuer,certificate --namespace "${NAMESPACE}" 2>/dev/null || true
    if kubectl get secret "${TLS_SECRET_NAME}" --namespace "${NAMESPACE}" >/dev/null 2>&1; then
        echo
        echo "=== Leaf certificate (${NAMESPACE}/${TLS_SECRET_NAME}) ==="
        kubectl get secret "${TLS_SECRET_NAME}" --namespace "${NAMESPACE}" \
            -o jsonpath='{.data.tls\.crt}' | base64 -d | \
            openssl x509 -noout -subject -issuer -dates -ext subjectAltName
    fi
    ;;
uninstall)
    require_context
    echo "Removing Valkey TLS PKI in namespace '${NAMESPACE}'..."
    kubectl delete certificate valkey-tls valkey-ca --namespace "${NAMESPACE}" --ignore-not-found 2>/dev/null || true
    kubectl delete issuer valkey-ca-issuer valkey-selfsigned-issuer --namespace "${NAMESPACE}" --ignore-not-found 2>/dev/null || true
    kubectl delete secret "${TLS_SECRET_NAME}" valkey-ca-secret --namespace "${NAMESPACE}" --ignore-not-found
    if [ "${2:-}" = "--all" ]; then
        echo "Uninstalling cert-manager from '${CERT_MANAGER_NAMESPACE}'..."
        helm uninstall cert-manager --namespace "${CERT_MANAGER_NAMESPACE}" 2>/dev/null || true
    fi
    ;;
*)
    usage
    ;;
esac
