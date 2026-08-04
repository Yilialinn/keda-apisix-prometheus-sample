#!/usr/bin/env bash

set -euo pipefail

SAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NAMESPACE="${NAMESPACE:-keda-apisix-demo}"
KEDA_NAMESPACE="${KEDA_NAMESPACE:-keda}"
KEDA_RELEASE="${KEDA_RELEASE:-keda}"
APISIX_RELEASE="${APISIX_RELEASE:-apisix}"

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Required command not found: $1" >&2
    exit 1
  fi
}

require_local_cluster() {
  local context
  context="$(kubectl config current-context 2>/dev/null || true)"
  if [[ -z "${context}" ]]; then
    echo "No Kubernetes context is selected." >&2
    exit 1
  fi

  if [[ "${ALLOW_NON_LOCAL_CLUSTER:-0}" != "1" && ! "${context}" =~ ^(kind-|k3d-) ]]; then
    echo "Refusing to modify non-local context '${context}'." >&2
    echo "Use a disposable kind/k3d cluster or set ALLOW_NON_LOCAL_CLUSTER=1 explicitly." >&2
    exit 1
  fi
}

wait_for_deployment() {
  local namespace="$1"
  local name="$2"
  kubectl -n "${namespace}" rollout status "deployment/${name}" --timeout=300s
}

backend_replicas() {
  kubectl -n "${NAMESPACE}" get deployment keda-demo-backend \
    -o jsonpath='{.status.readyReplicas}' 2>/dev/null | awk 'NF { print; found=1 } END { if (!found) print 0 }'
}
