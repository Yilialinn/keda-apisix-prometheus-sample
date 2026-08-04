# KEDA and Apache APISIX Sample Validation Report

Status: **Runtime Validated with `minReplicaCount: 1`**

Validator: Yilia Lin, Apache APISIX Committer

Validated: 2026-08-04

## Version matrix

| Component | Pinned version | Runtime evidence |
|---|---:|---|
| Apache APISIX | 3.17.0 | `apache/apisix:3.17.0-ubuntu`, ready |
| APISIX Helm chart | 2.16.0 | `apisix-2.16.0`, deployed |
| KEDA | 2.20.2 | `keda-2.20.2`, deployed |
| Prometheus | 3.13.2 | `prom/prometheus:v3.13.2`, ready |
| Kubernetes | 1.33.12 | kind control plane; `kubectl` client 1.33.3 |
| kind | 0.32.0 | Single-node disposable cluster |

The APISIX chart was configured in standalone mode with only the existing `prometheus` and `proxy-rewrite` plugins enabled. No APISIX source repository was modified.

## Results

| Check | Result | Runtime evidence |
|---|---|---|
| Static YAML and shell validation | Pass | All YAML parsed with Ruby Psych; all scripts passed `bash -n` |
| APISIX route | Pass | `GET http://apisix-gateway/demo` returned `200` |
| APISIX target scrape | Pass | Prometheus target `apisix-prometheus-metrics:9091` reported `health: up` with an empty `lastError` |
| Metric type and labels | Pass | Runtime endpoint declared `# TYPE apisix_http_status counter`; the sample series included `service="keda-demo"` |
| Query shape | Pass | Configured PromQL returned `resultType: vector` with exactly one element |
| Empty-series behavior | Pass | The raw query for `service="does-not-exist"` returned an empty vector; `or vector(0)` returned one zero-valued element before traffic |
| Initial replicas | Pass | One ready backend replica with `minReplicaCount: 1` |
| Scale-up | Pass | Run 1 reached 3 ready replicas before load stopped; runs 2 and 3 reached the configured maximum of 5 |
| Scale-down | Pass | All three runs returned to 1 after the one-minute rate and HPA stabilization windows decayed |
| Default-path HTTP results | Pass | Runs 1–3 recorded 659, 490, and 440 responses respectively; every recorded response was `200` |
| Prometheus outage | Pass | KEDA changed `Ready` to `False` with `TriggerError`; HPA events contained `FailedGetExternalMetric`; Prometheus was restored and rolled out successfully |
| Scale-to-zero boundary | Not supported by this sample | See the diagnostic below; the default remains `minReplicaCount: 1` |
| Cleanup | Pass | `REMOVE_KEDA=1 ./scripts/cleanup.sh` removed both namespaces; `helm list -A` returned an empty list |

## Scaling observations

The query was intentionally scoped to one APISIX Service:

```promql
sum(rate(apisix_http_status{service="keda-demo"}[1m])) or vector(0)
```

During the first run, the measured value increased from zero to approximately 4–8 requests per second and the ready replica count increased from 1 to 3. The load generator then stopped after recording 659 HTTP 200 responses. Because the PromQL range is one minute, the computed rate continued to reflect recently completed requests and the HPA temporarily reached 5 replicas before returning to 1. The second run reproduced scale-up to 5 and scale-down to 1, with 490 HTTP 200 responses while load was active. A third full run after pinning the final APISIX image and minimal plugin list recorded 440 HTTP 200 responses, reached 5 replicas, and returned to 1.

These figures validate behavior only. They are not throughput, latency, or capacity benchmarks.

## Prometheus outage

With `ignoreNullValues: "false"`, scaling Prometheus to zero produced visible failure state:

- ScaledObject `Ready=False`, reason `TriggerError`, message `Triggers defined in ScaledObject are not working correctly`.
- HPA events included `FailedGetExternalMetric` and `FailedComputeMetricsReplicas`.
- Restoring the Prometheus Deployment completed successfully.

## Scale-to-zero diagnostic

The optional diagnostic reached zero ready backend replicas. Requests then waited for an unavailable upstream, and client-side two-second timeouts occurred. The request-completion metric remained around `0.017` to `0.38`, below the configured activation threshold of `0.5`, long enough that the backend did not start dependably. After the diagnostic, the APISIX metric endpoint contained `499` and `502` series as well as the normal `200` series.

This is a signal-timing limitation, not a KEDA or APISIX performance conclusion: `apisix_http_status` increments when the request completes, so it is not a dependable activation signal when completion itself depends on starting a zero-replica upstream. The diagnostic was stopped, the default ScaledObject was restored, and the backend returned to one ready replica. The sample therefore does not claim scale-to-zero support.

## Scope

- The request rate is an ingress demand signal, not backend CPU use, saturation, or work complexity.
- The mapping is valid only when the selected APISIX Service corresponds to one backend workload.
- The sample scales the backend only; it does not scale APISIX.
- Thresholds are local demonstration values, not production sizing recommendations.
- No performance or reliability guarantee is inferred from this validation.
