#!/usr/bin/env bash

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

for command in kubectl helm curl jq; do
  require_command "${command}"
done
require_local_cluster

echo "Using Kubernetes context: $(kubectl config current-context)"

helm repo add kedacore https://kedacore.github.io/charts --force-update >/dev/null
helm repo add apisix https://apache.github.io/apisix-helm-chart --force-update >/dev/null
helm repo update kedacore apisix >/dev/null

kubectl apply -f "${SAMPLE_DIR}/manifests/namespace.yaml"
kubectl apply -f "${SAMPLE_DIR}/manifests/backend.yaml"
kubectl apply -f "${SAMPLE_DIR}/manifests/prometheus.yaml"

helm upgrade --install "${KEDA_RELEASE}" kedacore/keda \
  --version 2.20.2 \
  --namespace "${KEDA_NAMESPACE}" \
  --create-namespace \
  --wait \
  --timeout 5m

helm upgrade --install "${APISIX_RELEASE}" apisix/apisix \
  --version 2.16.0 \
  --namespace "${NAMESPACE}" \
  --values "${SAMPLE_DIR}/manifests/apisix-values.yaml" \
  --wait \
  --timeout 5m

kubectl apply -f "${SAMPLE_DIR}/manifests/load-generator.yaml"
kubectl apply -f "${SAMPLE_DIR}/manifests/scaledobject.yaml"

wait_for_deployment "${NAMESPACE}" keda-demo-backend
wait_for_deployment "${NAMESPACE}" prometheus
wait_for_deployment "${NAMESPACE}" apisix
wait_for_deployment "${KEDA_NAMESPACE}" keda-operator

echo "Waiting for Prometheus to scrape APISIX..."
kubectl -n "${NAMESPACE}" delete pod metrics-check --ignore-not-found >/dev/null
kubectl -n "${NAMESPACE}" run metrics-check \
  --image=curlimages/curl:8.12.1 \
  --restart=Never \
  --rm \
  --attach \
  --command -- sh -ec '
    for attempt in $(seq 1 60); do
      if curl -fsS http://prometheus:9090/api/v1/targets | grep -q "\"health\":\"up\""; then
        exit 0
      fi
      sleep 2
    done
    exit 1
  '

echo "Demo is ready. Run ./scripts/verify-scaling.sh next."
