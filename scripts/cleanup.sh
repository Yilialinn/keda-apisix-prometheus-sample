#!/usr/bin/env bash

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

for command in kubectl helm; do
  require_command "${command}"
done
require_local_cluster

kubectl delete namespace "${NAMESPACE}" --ignore-not-found --wait=true

if [[ "${REMOVE_KEDA:-0}" == "1" ]]; then
  helm uninstall "${KEDA_RELEASE}" --namespace "${KEDA_NAMESPACE}" || true
  kubectl delete namespace "${KEDA_NAMESPACE}" --ignore-not-found --wait=true
fi
