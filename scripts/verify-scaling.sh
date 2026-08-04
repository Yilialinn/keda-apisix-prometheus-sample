#!/usr/bin/env bash

set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

for command in kubectl curl jq; do
  require_command "${command}"
done
require_local_cluster

PROMETHEUS_PORT="${PROMETHEUS_PORT:-19090}"
APISIX_PORT="${APISIX_PORT:-19080}"
PROMETHEUS_PID=""
APISIX_PID=""

cleanup_runtime() {
  "${SAMPLE_DIR}/scripts/generate-load.sh" stop >/dev/null 2>&1 || true
  [[ -n "${PROMETHEUS_PID}" ]] && kill "${PROMETHEUS_PID}" >/dev/null 2>&1 || true
  [[ -n "${APISIX_PID}" ]] && kill "${APISIX_PID}" >/dev/null 2>&1 || true
  if [[ "${RUN_FAILURE_TESTS:-0}" == "1" ]]; then
    kubectl -n "${NAMESPACE}" scale deployment/prometheus --replicas=1 >/dev/null 2>&1 || true
  fi
  if [[ "${RUN_SCALE_TO_ZERO:-0}" == "1" ]]; then
    kubectl apply -f "${SAMPLE_DIR}/manifests/scaledobject.yaml" >/dev/null 2>&1 || true
  fi
}
trap cleanup_runtime EXIT INT TERM

kubectl -n "${NAMESPACE}" port-forward service/prometheus "${PROMETHEUS_PORT}:9090" >/dev/null 2>&1 &
PROMETHEUS_PID=$!
kubectl -n "${NAMESPACE}" port-forward service/apisix-gateway "${APISIX_PORT}:80" >/dev/null 2>&1 &
APISIX_PID=$!

for attempt in $(seq 1 60); do
  if curl -fsS "http://127.0.0.1:${PROMETHEUS_PORT}/-/ready" >/dev/null 2>&1 && \
     curl -fsS "http://127.0.0.1:${APISIX_PORT}/demo" >/dev/null 2>&1; then
    break
  fi
  if [[ "${attempt}" == "60" ]]; then
    echo "Port-forwards did not become ready." >&2
    exit 1
  fi
  sleep 1
done

prom_query() {
  local query="$1"
  curl -fsS --get "http://127.0.0.1:${PROMETHEUS_PORT}/api/v1/query" \
    --data-urlencode "query=${query}"
}

configured_query='sum(rate(apisix_http_status{service="keda-demo"}[1m])) or vector(0)'
missing_query='sum(rate(apisix_http_status{service="does-not-exist"}[1m]))'

configured_result="$(prom_query "${configured_query}")"
configured_length="$(jq -r '.data.result | length' <<<"${configured_result}")"
configured_type="$(jq -r '.data.resultType' <<<"${configured_result}")"
if [[ "${configured_length}" != "1" || "${configured_type}" != "vector" ]]; then
  echo "Configured query must return exactly one vector element." >&2
  jq . <<<"${configured_result}" >&2
  exit 1
fi

missing_length="$(prom_query "${missing_query}" | jq -r '.data.result | length')"
if [[ "${missing_length}" != "0" ]]; then
  echo "Expected the raw missing-series query to return no elements." >&2
  exit 1
fi

initial_replicas="$(backend_replicas)"
if [[ "${RUN_SCALE_TO_ZERO:-0}" != "1" && "${initial_replicas}" != "1" ]]; then
  echo "Expected one initial ready replica, found ${initial_replicas}." >&2
  exit 1
fi

echo "timestamp,ready_replicas,metric_value,scaledobject_ready,scaledobject_active"
sample_state() {
  local timestamp replicas metric ready active
  timestamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  replicas="$(backend_replicas)"
  metric="$(prom_query "${configured_query}" | jq -r '.data.result[0].value[1] // "0"')"
  ready="$(kubectl -n "${NAMESPACE}" get scaledobject keda-demo-backend -o json | jq -r '.status.conditions[]? | select(.type=="Ready") | .status' | tail -1)"
  active="$(kubectl -n "${NAMESPACE}" get scaledobject keda-demo-backend -o json | jq -r '.status.conditions[]? | select(.type=="Active") | .status' | tail -1)"
  echo "${timestamp},${replicas},${metric},${ready:-Unknown},${active:-Unknown}"
}

if [[ "${RUN_SCALE_TO_ZERO:-0}" == "1" ]]; then
  kubectl apply -f "${SAMPLE_DIR}/manifests/scaledobject-scale-to-zero.yaml" >/dev/null
  echo "Waiting for the optional scale-to-zero configuration to reach zero replicas..."
  for attempt in $(seq 1 90); do
    sample_state
    [[ "$(backend_replicas)" == "0" ]] && break
    [[ "${attempt}" == "90" ]] && { echo "Backend did not scale to zero." >&2; exit 1; }
    sleep 5
  done

  cold_start_failures=0
  "${SAMPLE_DIR}/scripts/generate-load.sh" start >/dev/null
  for attempt in $(seq 1 60); do
    code="$(curl -sS --connect-timeout 1 --max-time 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${APISIX_PORT}/demo" || true)"
    [[ "${code}" != "200" ]] && cold_start_failures=$((cold_start_failures + 1))
    sample_state
    [[ "$(backend_replicas)" -ge 1 ]] && break
    sleep 2
  done
  echo "scale_to_zero_cold_start_non_200_requests=${cold_start_failures}"
else
  "${SAMPLE_DIR}/scripts/generate-load.sh" start >/dev/null
fi

max_replicas=0
for attempt in $(seq 1 36); do
  sample_state
  replicas="$(backend_replicas)"
  if (( replicas > max_replicas )); then
    max_replicas="${replicas}"
  fi
  [[ "${replicas}" -ge 2 ]] && break
  [[ "${attempt}" == "36" ]] && { echo "Backend did not scale above one replica." >&2; exit 1; }
  sleep 5
done
echo "max_ready_replicas_observed=${max_replicas}"

echo "load_http_status_counts:"
kubectl -n "${NAMESPACE}" logs deployment/load-generator | \
  awk '{ counts[$2]++ } END { for (code in counts) print code, counts[code] }' | sort

"${SAMPLE_DIR}/scripts/generate-load.sh" stop >/dev/null
target_min=1
[[ "${RUN_SCALE_TO_ZERO:-0}" == "1" ]] && target_min=0
for attempt in $(seq 1 72); do
  sample_state
  replicas="$(backend_replicas)"
  [[ "${replicas}" -le "${target_min}" ]] && break
  [[ "${attempt}" == "72" ]] && { echo "Backend did not return to ${target_min} replicas." >&2; exit 1; }
  sleep 5
done

if [[ "${RUN_FAILURE_TESTS:-0}" == "1" ]]; then
  echo "Temporarily stopping Prometheus to verify scaler error visibility..."
  kubectl -n "${NAMESPACE}" scale deployment/prometheus --replicas=0 >/dev/null
  kubectl -n "${NAMESPACE}" wait --for=delete pod -l app.kubernetes.io/name=prometheus --timeout=120s >/dev/null

  failure_verified=0
  failure_status_json=""
  failure_events=""
  for attempt in $(seq 1 30); do
    failure_status_json="$(kubectl -n "${NAMESPACE}" get scaledobject keda-demo-backend -o json)"
    failure_ready="$(jq -r '.status.conditions[]? | select(.type=="Ready") | .status' <<<"${failure_status_json}" | tail -1)"
    failure_reason="$(jq -r '.status.conditions[]? | select(.type=="Ready") | .reason' <<<"${failure_status_json}" | tail -1)"
    failure_events="$(kubectl -n "${NAMESPACE}" get events --sort-by=.lastTimestamp)"
    if [[ "${failure_ready}" == "False" && "${failure_reason}" == "TriggerError" ]] && \
       grep -q 'FailedGetExternalMetric' <<<"${failure_events}"; then
      failure_verified=1
      break
    fi
    sleep 2
  done

  if [[ "${failure_verified}" != "1" ]]; then
    echo "Expected KEDA TriggerError and an HPA FailedGetExternalMetric event while Prometheus was unavailable." >&2
    jq '{conditions: .status.conditions, externalMetricNames: .status.externalMetricNames}' <<<"${failure_status_json}" >&2
    printf '%s\n' "${failure_events}" | tail -20 >&2
    exit 1
  fi

  jq '{conditions: .status.conditions, externalMetricNames: .status.externalMetricNames}' <<<"${failure_status_json}"
  printf '%s\n' "${failure_events}" | tail -20
  kubectl -n "${NAMESPACE}" scale deployment/prometheus --replicas=1 >/dev/null
  wait_for_deployment "${NAMESPACE}" prometheus

  recovery_verified=0
  for attempt in $(seq 1 30); do
    recovery_ready="$(kubectl -n "${NAMESPACE}" get scaledobject keda-demo-backend -o json | jq -r '.status.conditions[]? | select(.type=="Ready") | .status' | tail -1)"
    if [[ "${recovery_ready}" == "True" ]]; then
      recovery_verified=1
      break
    fi
    sleep 2
  done
  if [[ "${recovery_verified}" != "1" ]]; then
    echo "ScaledObject did not return to Ready=True after Prometheus recovered." >&2
    exit 1
  fi
fi

if [[ "${RUN_SCALE_TO_ZERO:-0}" == "1" ]]; then
  kubectl apply -f "${SAMPLE_DIR}/manifests/scaledobject.yaml" >/dev/null
fi

echo "Scaling verification completed successfully."
