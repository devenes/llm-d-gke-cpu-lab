# `T02` — Two Replicas, EPP Routing, and Endpoint-Label Failover

## 1. Purpose and Learning Objectives
`T02` verifies the core request-routing and endpoint-management capabilities of the `llm-d` Standalone Router (`envoy-proxy` + `epp`):
1. Confirms that `2` Ready vLLM CPU replicas are discovered by the Endpoint Picker (`llm_d_epp_ready_endpoints == 2.0`).
2. Proves that requests sent through `Service/llm-d-router-epp:80` traverse Envoy's gRPC `ext_proc` filter (`x-went-into-resp-headers: true`) and distribute across both vLLM Pods when prompts have distinct unshared prefixes.
3. Contrasts `llm-d` L7 per-request routing against a standard Kubernetes `ClusterIP` Service (`Service/experimental-small-vllm-vllm-basic-service:8000`).
4. Proves dynamic endpoint failover: removing the `InferencePool` selector label (`llm-d.ai/guide`) from one vLLM Pod immediately reduces `llm_d_epp_ready_endpoints` from `2.0` to `1.0`, routes `100%` of failover requests (`+4.0`) to the remaining active Pod (`0.0` requests to the unlabeled Pod), and restores `2.0` ready endpoints when the label is re-applied.

## 2. Hypothesis / Question Investigated
- **Question**: Does `llm-d-router-epp` actively mediate every HTTP request via gRPC `ext_proc`, distribute distinct uncached prompts across both replicas, and immediately stop sending traffic to a replica whose `InferencePool` label is removed?

## 3. Relevant Infrastructure and Components
- **Router Pod**: `Deployment/llm-d-router-epp` (`envoy-proxy` `:8081` + `epp` `:9002`/`:9090`) on `system-pool` (`e2-standard-4`)
- **Router Service**: `Service/llm-d-router-epp` (`ClusterIP`, port `80 -> 8081`)
- **Baseline Kubernetes Service**: `Service/experimental-small-vllm-vllm-basic-service` (`ClusterIP`, port `8000`)
- **InferencePool**: `InferencePool/llm-d-router` (`matchLabels: { llm-d.ai/guide: optimized-baseline }`)
- **Model-Server Replicas (`2`)**: `experimental-small-vllm-decode-5f848d95f7-87nlp` (`10.20.1.23`) and `experimental-small-vllm-decode-5f848d95f7-vc7ns` (`10.20.1.24`) on `cpu-inference-pool` (`c3-standard-22`)

## 4. Test Setup and Important Configuration
- Active Router Mode: **`optimized-baseline`** ([`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml)).
- Both vLLM Pods are scaled to `replicas: 2` and pre-warmed via `warmup_ready_pods()`.
- The 10 router requests use distinct prompt topics (`topic #0`..`topic #9`) so `prefix-cache-affinity-filter` does not pin them to a single cached prefix.

## 5. Step-by-Step Explanation of What the Test Runner Does
In `run_t02()` ([`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py)):
1. **Ensure `optimized-baseline` & `replicas: 2`**: Ensures the router is in `optimized-baseline` mode and `2` vLLM Pods are Ready and warmed.
2. **Router Workload (`10` Requests via `svc/llm-d-router-epp:80`)**:
   - Scrapes `vllm:request_success_total` on both vLLM Pods before the run.
   - Sends `10` streaming `POST /v1/chat/completions` requests through `svc/llm-d-router-epp:80`.
   - Checks every response for header `x-went-into-resp-headers: true`.
   - Scrapes both vLLM Pods after the run and computes `per_pod_request_delta`.
3. **Basic Kubernetes Service Comparison (`10` Requests via `svc/experimental-small-vllm-vllm-basic-service:8000`)**:
   - Opens a `kubectl port-forward` tunnel to `svc/experimental-small-vllm-vllm-basic-service:8000`.
   - Sends `10` streaming requests, checks for `x-went-into-resp-headers`, and records `per_pod_request_delta`.
4. **Endpoint Label Removal & Failover Proof**:
   - Selects `removed_pod = pods[0]` (`87nlp`) and `active_pod = pods[1]` (`vc7ns`).
   - Runs `kubectl label pod <removed_pod> llm-d.ai/guide- -n llm-d-cpu-lab` inside a `try / finally` block (guaranteeing label restoration even if an exception occurs).
   - Waits `4s` and scrapes EPP `:9090/metrics` to confirm `llm_d_epp_ready_endpoints == 1.0`.
   - Scrapes both vLLM Pods before failover, sends `4` requests through `svc/llm-d-router-epp:80`, and scrapes both vLLM Pods after failover to verify `removed_pod` received `0.0` requests and `active_pod` received `+4.0` requests.
   - Restores `llm-d.ai/guide=optimized-baseline` on `removed_pod` and verifies `llm_d_epp_ready_endpoints` returns to `2.0`.

## 6. Observed Results (From Stored Evidence Artifacts)
From [`artifacts/test-results/audit-2026-10-22/T02-epp-routing.json`](../../artifacts/test-results/audit-2026-10-22/T02-epp-routing.json), [`repro-2026-10-22/T02-epp-routing.json`](../../artifacts/test-results/repro-2026-10-22/T02-epp-routing.json), and [`gap-closure-2026-10-23/repro-subset-T00-T04/T02-epp-routing.json`](../../artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T02-epp-routing.json):

| Sub-Experiment / Metric | `audit-2026-10-22` (`87nlp` / `vc7ns`) | `repro-2026-10-22` (`flh2j` / `mjlnt`) | `gap-closure-2026-10-23` (`flh2j` / `mjlnt`) |
|---|---|---|---|
| **Overall Status** | **`PASS`** | **`PASS`** | **`PASS`** |
| **1. Router Workload (`10` Requests)** | `10 / 10` HTTP `200` | `10 / 10` HTTP `200` | `10 / 10` HTTP `200` |
| **`ext_proc` Header Confirmed (`x-went-into-resp-headers: true`)** | **`10 / 10`** | **`10 / 10`** | **`10 / 10`** |
| **Router TTFT `p50` / `p95`** | `0.7107s` / `0.7828s` | `0.7209s` / `0.7905s` | `0.6650s` / `0.7582s` |
| **Router Per-Pod Request Delta** | **`4.0` (`87nlp`) / `6.0` (`vc7ns`)** | **`5.0` (`flh2j`) / `5.0` (`mjlnt`)** | **`5.0` (`flh2j`) / `5.0` (`mjlnt`)** |
| **2. Basic K8s Service (`10` Requests via `port-forward svc/...`)** | `10 / 10` HTTP `200` (`0/10` `ext_proc`) | `10 / 10` HTTP `200` (`0/10` `ext_proc`) | `10 / 10` HTTP `200` (`0/10` `ext_proc`) |
| **Basic Service Per-Pod Request Delta** | **`10.0` (`87nlp`) / `0.0` (`vc7ns`)** | **`10.0` (`flh2j`) / `0.0` (`mjlnt`)** | **`10.0` (`flh2j`) / `0.0` (`mjlnt`)** |
| **3. Failover Test (`ready_endpoints_during_removal`)** | **`1.0`** | **`1.0`** | **`1.0`** |
| **Failover Requests Sent / Succeeded** | **`4 / 4`** | **`4 / 4`** | **`4 / 4`** |
| **Removed Pod Request Delta (`87nlp` / `flh2j`)** | **`0.0`** | **`0.0`** | **`0.0`** |
| **Active Pod Request Delta (`vc7ns` / `mjlnt`)** | **`+4.0`** | **`+4.0`** | **`+4.0`** |
| **Ready Endpoints After Label Restore** | **`2.0`** | **`2.0`** | **`2.0`** |

## 7. Metric Definitions & How to Interpret Results
- **`x-went-into-resp-headers: true`**: Response header injected by `epp` during the `response_headers` phase of Envoy's gRPC `ext_proc` filter. Its presence on `10/10` router requests (and `0/10` basic Service requests) is direct cryptographic-grade proof that EPP processed the request.
- **`per_pod_request_delta`**: Change in `vllm:request_success_total` scraped directly from each vLLM Pod's `:8000/metrics` before and after a workload phase.
- **Why Basic Service Showed `10.0 / 0.0` in `T02` (vs. `6.0 / 6.0` in `T11`)**:
  - In `T02`, we connected via `kubectl port-forward svc/experimental-small-vllm-vllm-basic-service 8000`. Because `kubectl port-forward svc/...` resolves the Service selector once on the client to a single Pod IP (`pods[0]`), all 10 requests over that port-forward tunnel went to `pods[0]` (`10.0 / 0.0`). By contrast, port-forwarding to `svc/llm-d-router-epp:80` terminates at Envoy, which routes each HTTP request at Layer 7 across both upstream Pod IPs (`4 / 6` or `5 / 5`). (In `T11`, we explicitly opened separate port-forwards to both Pod endpoints to test a fair `6 / 6` L4 round-robin baseline.)

## 8. What the Evidence Proves
- `llm-d-router-epp` discovers both CPU model-server replicas via `InferencePool/llm-d-router` and routes per-request at Layer 7 via gRPC `ext_proc`.
- Removing the `llm-d.ai/guide` label from a Pod immediately removes it from EPP's active endpoint table (`ready_endpoints: 2.0 -> 1.0`) and steers `100%` of subsequent requests (`+4.0 / 0.0`) to the remaining replica with zero failed requests.

## 9. What the Evidence Does Not Prove
- `T02` uses short, distinct prompts (`~45` tokens) to verify basic routing and failover; it does not test prefix-cache reuse (tested in `T03`, `T04`, and `T11`) or high concurrency (`T05`).

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- `kubectl port-forward svc/...` pins to a single backing Pod IP for the lifetime of the port-forward process, which is why `T02` documents `10 / 0` on the basic Service and `T11` uses explicit per-endpoint alternation (`6 / 6`).

## 11. Exact Historical Evidence Paths
- Primary Audited Run: [`artifacts/test-results/audit-2026-10-22/T02-epp-routing.json`](../../artifacts/test-results/audit-2026-10-22/T02-epp-routing.json)
- Clean Subset Reproducibility Run 1: [`artifacts/test-results/repro-2026-10-22/T02-epp-routing.json`](../../artifacts/test-results/repro-2026-10-22/T02-epp-routing.json)
- Gap-Closure Subset Repro Run: [`artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T02-epp-routing.json`](../../artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T02-epp-routing.json)
- Initial Baseline Run: [`artifacts/test-results/T02-epp-routing.json`](../../artifacts/test-results/T02-epp-routing.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
python3 scripts/benchmark_runner.py --tests T02 --output-dir artifacts/test-results/manual-recheck
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires `2` Ready vLLM Pods and `llm-d-router-epp` running in `optimized-baseline` mode.
- **Safety & Cluster Impact**: Temporarily removes label `llm-d.ai/guide` from `pods[0]` for ~10 seconds inside a `try / finally` block and restores `llm-d.ai/guide=optimized-baseline` before exiting.

## 14. Concise Conclusion
`T02` passed across all runs, proving that `llm-d` Envoy + EPP routing via `ext_proc` distributes traffic across replicas and achieves zero-drop failover (`0.0` requests to the removed Pod, `+4.0` to the active Pod) upon endpoint label removal.

---

**Previous Test**: [**`T01 — CPU Model Serving Smoke Test`**](./T01-model-serving.md) | **Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T03 — Approximate Prefix-Cache Routing`**](./T03-approximate-prefix-cache-routing.md)
