# `T10` — Monitoring and Telemetry Correctness (Live Scrape & Cloud Monitoring TimeSeries)

## 1. Purpose and Learning Objectives
`T10` verifies that observability in `llm-d-gke-cpu-lab` works end-to-end across in-cluster Prometheus endpoints, **Google Cloud Managed Service for Prometheus (GMP)** `PodMonitoring` scrapers, and the **Google Cloud Monitoring `timeSeries` API** backing our custom dashboard ([`infra/terraform/monitoring.tf`](../../infra/terraform/monitoring.tf)):
1. Verifies that both EPP (`:9090/metrics` with Bearer token auth) and vLLM (`:8000/metrics`) expose healthy Prometheus series (`> 100` series on EPP, `> 50` series on each vLLM Pod).
2. Sends `2` live inference requests through `svc/llm-d-router-epp:80` and verifies that **both** `llm_d_epp_request_total` and `vllm:request_success_total` increment by **exact `+2.0` deltas**.
3. Queries the live Google Cloud Monitoring REST API (`https://monitoring.googleapis.com/v3/projects/<project_id>/timeSeries`) for **all 12 metric types** configured on the Terraform dashboard and confirms that **12 out of 12** return active time series.
4. Audits the `PodMonitoring` resources in `llm-d-cpu-lab` and documents the duplicate auto-generated `PodMonitoring` resource (`gke-ac-5fc7d6...`) created by GKE `auto_monitoring_config { scope = "ALL" }`.

## 2. Hypothesis / Question Investigated
- **Question**: Do live inference requests increment EPP and vLLM Prometheus counters `1:1`, and are all 12 Kubernetes, vLLM, and EPP metric types on the Cloud Monitoring dashboard actively ingested into Google Cloud Monitoring?

## 3. Relevant Infrastructure and Components
- **EPP Metrics Endpoint**: `llm-d-router-epp:9090/metrics` (authenticated via [`deploy/llm-d/rbac-metrics-reader.yaml`](../../deploy/llm-d/rbac-metrics-reader.yaml) and scraped via `PodMonitoring/llm-d-router` from [`deploy/llm-d/monitoring-gke.values.yaml`](../../deploy/llm-d/monitoring-gke.values.yaml))
- **vLLM Metrics Endpoint**: `experimental-small-vllm-decode:8000/metrics` (scraped via [`deploy/monitoring/podmonitoring-vllm.yaml`](../../deploy/monitoring/podmonitoring-vllm.yaml) and GKE Auto-Monitoring `PodMonitoring/gke-ac-5fc7d6...`)
- **Cloud Monitoring Dashboard**: `google_monitoring_dashboard.llm_d_cpu_dashboard` (`llm-d CPU Inference Lab (llm-d-cpu-lab)` in [`infra/terraform/monitoring.tf`](../../infra/terraform/monitoring.tf))
- **Runner Function**: `run_t10()` in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py#L1617-L1702)

## 4. Test Setup and Important Configuration
- Requires `gcloud auth print-access-token` to query the Google Cloud Monitoring v3 `timeSeries` REST API over a 60-minute lookback window (`interval.startTime` to `interval.endTime`).
- Evaluates all 12 metric types used across the 10 widgets in [`infra/terraform/monitoring.tf`](../../infra/terraform/monitoring.tf).

## 5. Step-by-Step Explanation of What the Test Runner Does
In `run_t10()` ([`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py)):
1. **Live Counter Delta Verification**:
   - Scrapes EPP (`:9090/metrics`) and all Ready vLLM Pods (`:8000/metrics`) before the probe (`epp_before`, `vllm_before`).
   - Sends `2` streaming `POST /v1/chat/completions` probe requests through `svc/llm-d-router-epp:80`.
   - Scrapes EPP and all vLLM Pods after the probe (`epp_after`, `vllm_after`) and verifies `epp_request_total_delta == 2.0` and `vllm_request_success_total_delta == 2.0`.
2. **Cloud Monitoring v3 `timeSeries` API Verification**:
   - Obtains an OAuth2 access token via `gcloud auth print-access-token`.
   - For each of the 12 dashboard metric types (`3` `kubernetes.io/container/*` + `9` `prometheus.googleapis.com/*`), queries `GET https://monitoring.googleapis.com/v3/projects/<project_id>/timeSeries` filtered to `cluster = "llm-d-cpu-lab"` / `namespace = "llm-d-cpu-lab"`.
   - Records the active `series_count` for each metric type and verifies `series_count > 0` for all 12.
3. **`PodMonitoring` Resource Audit**:
   - Queries `kubectl get podmonitoring -n llm-d-cpu-lab -o json` and records all active `PodMonitoring` objects and their status conditions.

## 6. Observed Results (From Stored Evidence Artifacts)
From [`artifacts/test-results/audit-2026-10-22/T10-monitoring-telemetry.json`](../../artifacts/test-results/audit-2026-10-22/T10-monitoring-telemetry.json) and [`artifacts/test-results/gap-closure-2026-10-23/T10-monitoring-telemetry.json`](../../artifacts/test-results/gap-closure-2026-10-23/T10-monitoring-telemetry.json):

### 6.1 Live Counter Delta Verification
- `probe_requests_sent`: **`2`**
- `epp_request_total_delta`: **`+2.0`**
- `vllm_request_success_total_delta`: **`+2.0`**

### 6.2 Cloud Monitoring `timeSeries` Ingestion (`12 / 12` Active)

| Dashboard Metric Type (`infra/terraform/monitoring.tf`) | Active Series (`audit-2026-10-22`) | Active Series (`gap-closure-2026-10-23`) | Status |
|---|---|---|---|
| `kubernetes.io/container/cpu/core_usage_time` | `86` | `102` | Active |
| `kubernetes.io/container/memory/used_bytes` | `172` | `204` | Active |
| `kubernetes.io/container/restart_count` | `87` | `103` | Active |
| `prometheus.googleapis.com/llm_d_epp_ready_endpoints/gauge` | `9` | `11` | Active |
| `prometheus.googleapis.com/llm_d_epp_kv_cache_events_active_subscribers/gauge` | `1` | `2` | Active |
| `prometheus.googleapis.com/llm_d_epp_request_total/counter` | `11` | `14` | Active |
| `prometheus.googleapis.com/vllm:time_to_first_token_seconds/histogram` | `15` | `15` | Active |
| `prometheus.googleapis.com/vllm:generation_tokens_total/counter` | `15` | `15` | Active |
| `prometheus.googleapis.com/vllm:prefix_cache_queries_total/counter` | `15` | `15` | Active |
| `prometheus.googleapis.com/vllm:prefix_cache_hits_total/counter` | `15` | `15` | Active |
| `prometheus.googleapis.com/vllm:num_requests_running/gauge` | `15` | `15` | Active |
| `prometheus.googleapis.com/llm_d_epp_flow_control_queue_size/gauge` | `4` | `4` | Active |

### 6.3 `PodMonitoring` Audit Finding
Active `PodMonitoring` resources in `llm-d-cpu-lab`:
1. `llm-d-router` (scrapes EPP `:9090/metrics` every `10s`)
2. `vllm-cpu-modelserver` (explicit manifest in [`deploy/monitoring/podmonitoring-vllm.yaml`](../../deploy/monitoring/podmonitoring-vllm.yaml), scrapes vLLM `:8000/metrics` every `15s`)
3. `gke-ac-5fc7d6c55e435c9003a323e6629635e266383d4a2dd6ea79d8dd99bfd1cf114a` (auto-created by GKE `auto_monitoring_config.scope = "ALL"`, also scrapes vLLM `:8000/metrics` every `15s`)

## 7. Metric Definitions & How to Interpret Results
- **`series_count` in Cloud Monitoring**: Each unique combination of Pod name (across historicalReplicaSets in the 60-minute window) and metric label produces a distinct time series in Cloud Monitoring. Having `series_count > 0` for all 12 metric types proves that GMP scraping, RBAC authentication on `:9090/metrics`, and Cloud Monitoring ingestion all succeeded.

## 8. What the Evidence Proves
- In-cluster Prometheus endpoints on both EPP (`:9090`) and vLLM (`:8000`) increment accurately (`+2.0` for `2` requests) and are actively scraped and ingested into Google Cloud Monitoring across all 12 dashboard metric types.

## 9. What the Evidence Does Not Prove
- `T10` verifies metric scraping and time-series ingestion; it does not configure Cloud Monitoring alerting policies or PagerDuty/Slack notification channels.

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- As documented in `podmonitoring_audit_finding`, having both `auto_monitoring_config.scope = "ALL"` and explicit `vllm-cpu-modelserver` creates two `PodMonitoring` resources targeting vLLM port `8000`. Both are healthy (`ConfigurationCreateSuccess = True`), and in a production deployment operators can omit one of the two to avoid duplicate scraping.

## 11. Exact Historical Evidence Paths
- Gap-Closure Audit Run: [`artifacts/test-results/gap-closure-2026-10-23/T10-monitoring-telemetry.json`](../../artifacts/test-results/gap-closure-2026-10-23/T10-monitoring-telemetry.json)
- Primary Audited Run: [`artifacts/test-results/audit-2026-10-22/T10-monitoring-telemetry.json`](../../artifacts/test-results/audit-2026-10-22/T10-monitoring-telemetry.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
python3 scripts/benchmark_runner.py --tests T10 --output-dir artifacts/test-results/manual-recheck
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires GKE Managed Prometheus enabled, `PodMonitoring` resources active, and `gcloud` Monitoring Viewer permissions.
- **Safety & Cluster Impact**: Non-disruptive; sends 2 probe requests and performs read-only Cloud Monitoring API queries.

## 14. Concise Conclusion
`T10` passed across both runs, confirming exact `+2.0` live counter deltas on EPP and vLLM and `12/12` active time-series ingestion in Google Cloud Monitoring.

---

**Previous Test**: [**`T09 — Infrastructure Consistency & Safety`**](./T09-infrastructure-consistency.md) | **Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T11 — 3-Way Cache Routing Ablation Study`**](./T11-cache-routing-ablation.md)
