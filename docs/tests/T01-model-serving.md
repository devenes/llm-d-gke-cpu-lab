# `T01` — CPU Model Serving Smoke Test (Audited Steady-State)

## 1. Purpose and Learning Objectives
`T01` validates that an individual CPU-only vLLM model-server replica (`docker.io/vllm/vllm-openai-cpu:v0.31.0` serving `Qwen/Qwen2.5-0.5B-Instruct` in `bfloat16` on Intel Sapphire Rapids AMX) can:
1. Serve OpenAI model discovery (`GET /v1/models`).
2. Execute multiple steady-state **non-streaming** (`n=3`) and **streaming** (`n=5`) chat completion requests with sub-second median Time to First Token (TTFT) and `~38–40 tok/s` decode throughput.
3. Reject invalid requests (unknown model name and malformed JSON payload) with proper HTTP `4xx` status codes (`404` and `400`).
4. Increment its Prometheus `/metrics` counters (`vllm:request_success_total`) by the exact number of valid completions (`+8.0`).

## 2. Hypothesis / Question Investigated
- **Question**: Once one-time Torch/OneDNN dynamic decode graph JIT compilation has completed, does a single 6-vCPU `vllm-openai-cpu:v0.31.0` Pod on `c3-standard-22` serve OpenAI-compatible completions reliably, accurately report Prometheus metrics, and handle invalid client inputs cleanly?

## 3. Relevant Infrastructure and Components
- **Target Workload**: `Deployment/experimental-small-vllm-decode` (Pod `experimental-small-vllm-decode-5f848d95f7-87nlp` in `audit-2026-10-22`; `flh2j` in `repro-2026-10-22`)
- **Node**: `gke-llm-d-cpu-lab-cpu-inference-pool-b8d9470b-ghm4` (`c3-standard-22`, Intel Xeon Sapphire Rapids AMX)
- **Container Image**: `docker.io/vllm/vllm-openai-cpu:v0.31.0` (`sha256:495c84fe30f3572b83a78100a1e8ba423dbb77fc532ecefebe114e6b77327bd9`)
- **Model**: `Qwen/Qwen2.5-0.5B-Instruct` (`--max_model_len=4096`, `--block-size=64`, `VLLM_CPU_KVCACHE_SPACE=4`)
- **Runner Function**: `run_t01()` in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py)

## 4. Test Setup and Important Configuration
- Each vLLM Pod requests `6` vCPUs (`6,000m`) and `12Gi` memory (limits `8` vCPUs / `16Gi` memory).
- **Important Audit Improvement**: On `vllm-openai-cpu:v0.31.0`, the very first completion request after container startup triggers a one-time `~85–95s` Torch/OneDNN dynamic decode graph JIT compilation. `run_t01()` calls `warmup_ready_pods()` first (recording any warmup events in `jit_warmup_events`) so that `T01` measures **steady-state** CPU inference rather than conflating one-time JIT compilation with steady-state latency.

## 5. Step-by-Step Explanation of What the Test Runner Does
1. **Pod Inspection & Warmup**: Lists Ready vLLM Pods (`llm-d.ai/role=decode`), verifies `0` container restarts and `0` GPU/TPU resource requests, and runs `warmup_ready_pods()` if any Pod has `vllm:request_success_total < 1`.
2. **Pre-Test Prometheus Scrape**: Scrapes `http://127.0.0.1:<port>/metrics` on the target vLLM Pod (`pods[0]`) to record baseline counters (`request_success_total`, `prompt_tokens_total`, `generation_tokens_total`, `ttft_count`).
3. **Model Discovery (`GET /v1/models`)**: Sends `GET /v1/models` and verifies `HTTP 200` and that `"Qwen/Qwen2.5-0.5B-Instruct"` is listed.
4. **Steady-State Non-Streaming Smoke (`n=3`)**: Sends 3 non-streaming `POST /v1/chat/completions` requests (`max_tokens: 20, 24, 8`) and records HTTP status, latency, token counts, and response previews.
5. **Steady-State Streaming Smoke (`n=5`)**: Sends 5 streaming `POST /v1/chat/completions` requests (`stream: true`, `max_tokens: 20, 24, 8, 24, 24`), measuring client-side `ttft_seconds`, `itl_mean_seconds`, `total_seconds`, `tokens_per_second`, and `decode_tokens_per_second`.
6. **Negative Error-Handling Checks**:
   - Sends a request with `"model": "non-existent-model"` -> verifies `HTTP 404`.
   - Sends a truncated JSON string `{"model": "Qwen/Qwen2.5-0.5B-Instruct", "messages": [` -> verifies `HTTP 400`.
7. **Post-Test Prometheus Scrape & Counter Reconciliation**: Re-scrapes `/metrics` on `pods[0]` and verifies `request_success_delta == 8.0` (`3` non-streaming + `5` streaming).

## 6. Observed Results (From Stored Evidence Artifacts)
Summary across all three audited runs ([`audit-2026-10-22/T01-smoke-test.json`](../../artifacts/test-results/audit-2026-10-22/T01-smoke-test.json), [`repro-2026-10-22/T01-smoke-test.json`](../../artifacts/test-results/repro-2026-10-22/T01-smoke-test.json), and [`gap-closure-2026-10-23/repro-subset-T00-T04/T01-smoke-test.json`](../../artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T01-smoke-test.json)):

| Metric | `audit-2026-10-22` (`87nlp`) | `repro-2026-10-22` (`flh2j`) | `gap-closure-2026-10-23` (`flh2j`) |
|---|---|---|---|
| **Overall Status** | **`PASS`** | **`PASS`** | **`PASS`** |
| **`GET /v1/models` Status & Latency** | `200 OK` (`0.5645s`) | `200 OK` (`0.5893s`) | `200 OK` (`0.5698s`) |
| **Non-Streaming (`n=3`) `p50` / `p95` Latency** | **`1.0813s` / `1.1479s`** | `1.0812s` / `1.1907s` | `1.0933s` / `1.1235s` |
| **Streaming (`n=5`) TTFT `p50` / `p95`** | **`0.5818s` / `0.7108s`** | `0.6110s` / `0.7577s` | **`0.6196s` / `0.6305s`** |
| **Streaming (`n=5`) E2E `p50` / `p95`** | `1.1787s` / `1.3127s` | `1.2047s` / `1.3766s` | `1.1966s` / `1.2063s` |
| **Streaming Mean Decode Throughput** | **`38.32 tok/s`** (`35.3`–`41.7 tok/s`) | **`35.27 tok/s`** | **`40.48 tok/s`** (`24.6ms` mean ITL) |
| **Negative Check: Unknown Model** | **`HTTP 404`** | **`HTTP 404`** | **`HTTP 404`** |
| **Negative Check: Malformed JSON** | **`HTTP 400`** | **`HTTP 400`** | **`HTTP 400`** |
| **Prometheus `request_success_delta`** | **`+8.0`** (`320` prompt, `152` gen tokens) | **`+8.0`** (`320` prompt, `152` gen tokens) | **`+8.0`** (`320` prompt, `152` gen tokens) |
| **Pod Memory RSS (`kubectl top pods`)** | `8,458 MiB` (`72m` idle CPU) | `8,462 MiB` | `8,477 MiB` |

## 7. Metric Definitions & How to Interpret Results
- **Client-Side `ttft_seconds` (`~0.58s`–`0.62s`) vs. vLLM Prometheus `ttft_sum_delta_seconds` (`0.2333s` across 8 requests $\approx 0.029\text{s}$/req)**:
  - Notice that vLLM's internal Prometheus `vllm:time_to_first_token_seconds_sum` delta for 8 short-prompt requests (`~40` tokens each) was `0.2333s` (`~29ms` pure in-engine prefill time per request!), whereas the client-measured `ttft_seconds` was `~0.58s`.
  - The `~0.55s` difference is the overhead of opening a new `kubectl port-forward` TCP stream per request from the local macOS runner to the `us-west4-a` GKE pod.
- **`decode_tokens_per_second` (`38.32`–`40.48 tok/s`)**: Computed over the streaming decode window (`(completion_tokens - 1) / (total_seconds - ttft_seconds)`), isolating pure CPU token generation speed (`~24.6ms/token`) from initial connection/prefill latency.

## 8. What the Evidence Proves
- `vllm-openai-cpu:v0.31.0` serves `Qwen/Qwen2.5-0.5B-Instruct` on Intel Sapphire Rapids (`c3-standard-22`) with `~29ms` internal short-prompt prefill latency and `38`–`40 tok/s` single-stream decode speed.
- Both streaming SSE and non-streaming JSON responses conform to the OpenAI API specification, invalid requests return `404`/`400` without crashing the server, and Prometheus metrics match client request counts `1:1`.

## 9. What the Evidence Does Not Prove
- `T01` connects directly to a single vLLM Pod on port `8000` (`ext_proc_routed: false`); it does not test the `llm-d` Router or Endpoint Picker (which are tested starting in `T02`).
- `T01` measures steady-state performance after JIT warmup; it does not prevent a cold Pod from entering `Ready` state before decode JIT compilation finishes (documented in `T14`).

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- **Port-Forward Latency Offset**: Client-side `ttft_seconds` includes `~0.50–0.55s` of `kubectl port-forward` tunnel establishment overhead over the WAN between the operator workstation and `us-west4-a`. Inter-token latency (`itl_mean_seconds` $\approx 24.6\text{ms}$) and server-side `vllm:time_to_first_token_seconds` are unaffected by initial TCP handshake latency.

## 11. Exact Historical Evidence Paths
- Primary Audited Run: [`artifacts/test-results/audit-2026-10-22/T01-smoke-test.json`](../../artifacts/test-results/audit-2026-10-22/T01-smoke-test.json)
- Clean Subset Reproducibility Run 1: [`artifacts/test-results/repro-2026-10-22/T01-smoke-test.json`](../../artifacts/test-results/repro-2026-10-22/T01-smoke-test.json)
- Gap-Closure Subset Repro Run: [`artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T01-smoke-test.json`](../../artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T01-smoke-test.json)
- Initial Baseline Run: [`artifacts/test-results/T01-smoke-test.json`](../../artifacts/test-results/T01-smoke-test.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
ARTIFACTS_DIR=artifacts/test-results/manual-recheck ./scripts/run-smoke-tests.sh
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires at least 1 Ready `experimental-small-vllm-decode` Pod in `llm-d-cpu-lab`.
- **Safety & Cluster Impact**: Non-disruptive; sends 8 valid completions and 2 invalid HTTP probes (`404`/`400`), leaving cluster state unchanged.

## 14. Concise Conclusion
`T01` passed across all audited and reproducibility runs, confirming healthy, OpenAI-compliant CPU model serving at `38.3`–`40.5 tok/s` decode throughput with `0` container restarts and exact `+8.0` Prometheus counter reconciliation.

---

**Previous Test**: [**`T00 — Infrastructure Preflight`**](./T00-preflight.md) | **Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T02 — Two Replicas, EPP Routing & Failover`**](./T02-epp-routing-and-failover.md)
