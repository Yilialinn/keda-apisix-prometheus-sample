#!/usr/bin/env bash

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

require_command kubectl
require_local_cluster

action="${1:-status}"
case "${action}" in
  start)
    kubectl -n "${NAMESPACE}" scale deployment/load-generator --replicas=1
    wait_for_deployment "${NAMESPACE}" load-generator
    echo "Load generation started."
    ;;
  stop)
    kubectl -n "${NAMESPACE}" scale deployment/load-generator --replicas=0
    echo "Load generation stopped."
    ;;
  status)
    kubectl -n "${NAMESPACE}" get deployment load-generator
    ;;
  *)
    echo "Usage: $0 {start|stop|status}" >&2
    exit 2
    ;;
esac
