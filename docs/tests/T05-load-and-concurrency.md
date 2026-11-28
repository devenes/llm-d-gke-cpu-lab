# `T05` — Load-Aware Routing and Concurrency Benchmark (3 Repetitions per Level)

## 1. Purpose and Learning Objectives
`T05` evaluates how the CPU-only `llm-d` deployment scales across increasing concurrent client load (`concurrency = 1, 2, 4, 8, 16`). Its learning objectives are to:
1. Measure aggregate output token throughput (`tokens/sec`), Time to First Token (`TTFT` `p50` and `p95`), Inter-Token Latency (`ITL`), and End-to-End (`E2E`) latency across **3 independent repetitions per concurrency level** (reporting mean and standard deviation).
2. Enforce **token-length consistency (`max_tokens = 20`)** across all concurrency levels (fixing an earlier baseline flaw where `conc=16` used `max_tokens=16`).
3. Cross-verify client-side counted completion tokens against server-side vLLM Prometheus `vllm:generation_tokens_total` counter deltas on every single trial (`80 == 80.0`, `160 == 160.0`, `320 == 320.0`).
4. Understand how `prefix-cache-affinity-filter` (`peakPrefillThroughput: 350`) and `token-load-scorer` interact when requests have short vs. long uncached prompt suffixes.

## 2. Hypothesis / Question Investigated
- **Question**: Can `vllm-openai-cpu:v0.31.0` on Intel Sapphire Rapids (`c3-standard-22`) behind `llm-d-router-epp` scale output token throughput via continuous batching across concurrency levels `1, 2, 4, 8, 16` with `0%` errors, and how does prefix-cache stickiness behave under concurrent load?

## 3. Relevant Infrastructure and Components
- **Router Configuration**: [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml) (`approx-prefix-cache-producer`, `inflight-load-producer`, `prefix-cache-affinity-filter` with `peakPrefillThroughput: 350`, `token-load-scorer`)
- **Model-Server Replicas (`2`)**: `experimental-small-vllm-decode` Pods (`87nlp` and `vc7ns` in `audit-2026-10-22`; `s5rbv` and `v2kg2` in initial `T05-load-benchmark.json`)
- **Runner Function**: `run_t05()` in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py#L1030-L1153)

## 4. Test Setup and Important Configuration
- **Concurrency Levels**: `[1, 2, 4, 8, 16]`.
- **Repetitions per Level**: `3` (`15` total benchmark batches).
- **Requests per Repetition**: `4` requests for `conc = 1, 2, 4`; `8` requests for `conc = 8`; `16` requests for `conc = 16`.
- **Consistent Generation Length**: `max_tokens = 20` across all concurrency levels.
- **Dedicated Warmup**: Before starting the 3-repetition sweep, `run_t05()` sends 2 warmup requests with `shared_bench_prefix` so the shared prefix (`~128` cached tokens out of `~148` total prompt tokens) is warm in the cache before Trial 1 of `conc = 1`.

## 5. Step-by-Step Explanation of What the Test Runner Does
1. Switches `llm-d-router` to `optimized-baseline` mode and verifies `2` Ready, JIT-warmed vLLM replicas.
2. Opens a `kubectl port-forward` to `svc/llm-d-router-epp:80` and sends `2` warmup requests with `shared_bench_prefix`.
3. Iterates over `conc in [1, 2, 4, 8, 16]` and `rep in [1, 2, 3]`:
   - Scrapes all vLLM Pods (`vllm_before`).
   - Uses `ThreadPoolExecutor(max_workers=conc)` to dispatch `num_reqs` concurrent streaming `POST /v1/chat/completions` requests (`max_tokens=20`).
   - Measures wall-clock duration (`wall_time`), scrapes all vLLM Pods (`vllm_after`), and computes:
     - `client_output_tokens` and `server_prometheus_output_tokens` (`vllm:generation_tokens_total` delta).
     - `client_output_tps` and `server_output_tps` (`tokens / wall_time`).
     - `ttft_p50_seconds`, `ttft_p95_seconds`, `e2e_p50_seconds`, `e2e_p95_seconds`, `itl_mean_seconds`, `prefix_cache_hit_rate`, and `per_replica_requests`.
4. Computes mean and standard deviation (`statistics.mean`, `statistics.stdev`) across the 3 repetitions for each concurrency level and records `kubectl top pods`.

## 6. Observed Results (From Stored Evidence Artifacts)

### 6.1 Audited 3-Repetition Concurrency Sweep (`audit-2026-10-22/T05-load-benchmark.json`)
From [`artifacts/test-results/audit-2026-10-22/T05-load-benchmark.json`](../../artifacts/test-results/audit-2026-10-22/T05-load-benchmark.json):

| Concurrency | Reps | Reqs / Rep | `max_tokens` | Errors | Output Throughput Mean ± SD (`tok/s`) | Trial Throughput Range (`tok/s`) | TTFT `p50` Mean (`s`) | TTFT `p95` Mean (`s`) | E2E `p95` Mean (`s`) | ITL Mean (`s`) | Cache Hit Rate | Client vs Server Tokens / Rep |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| **`1`** | `3` | `4` | `20` | **`0`** (`0%`) | **`17.93 ± 0.13`** | `17.79` – `18.04` | `0.6321s` | `0.6413s` | `1.1302s` | `0.0253s` | `86.20%` | `80` == `80.0` |
| **`2`** | `3` | `4` | `20` | **`0`** (`0%`) | **`33.68 ± 1.31`** | `32.56` – `35.12` | `0.6590s` | `0.7098s` | `1.2258s` | `0.0270s` | `86.20%` | `80` == `80.0` |
| **`4`** | `3` | `4` | `20` | **`0`** (`0%`) | **`67.35 ± 0.92`** | `66.29` – `67.99` | `0.6808s` | `0.6813s` | `1.1865s` | `0.0268s` | `86.20%` | `80` == `80.0` |
| **`8`** | `3` | `8` | `20` | **`0`** (`0%`) | **`122.53 ± 9.89`** | `111.27` – `129.82` | `0.7768s` | `0.7782s` | `1.3103s` | `0.0282s` | `86.20%` | `160` == `160.0` |
| **`16`** | `3` | `16` | `20` | **`0`** (`0%`) | **`224.65 ± 11.14`** | `214.05` – `236.27` | `0.8442s` | `0.8466s` | `1.4240s` | `0.0314s` | `85.80%` | `320` == `320.0` |

### 6.2 Comparison with Initial Longer-Prompt Sweep (`artifacts/test-results/T05-load-benchmark.json`)
In the initial single-trial run ([`artifacts/test-results/T05-load-benchmark.json`](../../artifacts/test-results/T05-load-benchmark.json)), where the prompt had a larger uncached token footprint (`~30%` uncached tokens per request), `prefix-cache-affinity-filter` (`peakPrefillThroughput: 350`) exceeded its estimated prefill wait threshold and spilled load across **both** replicas (`s5rbv` / `v2kg2`):
- `conc = 1`: `14.35 tok/s`, split **`2.0 / 2.0`**
- `conc = 2`: `19.33 tok/s`, split **`2.0 / 2.0`**
- `conc = 4`: `44.04 tok/s`, split **`1.0 / 3.0`**
- `conc = 8`: `78.26 tok/s`, split **`3.0 / 5.0`**
- `conc = 16`: `145.93 tok/s`, split **`7.0 / 9.0`**

By contrast, in [`audit-2026-10-22/T05-load-benchmark.json`](../../artifacts/test-results/audit-2026-10-22/T05-load-benchmark.json), because `shared_bench_prefix` was `86.20%` cached on `vc7ns` (leaving only `~20` uncached tokens per request = `320` uncached tokens across all 16 concurrent requests, or `< 1s` of estimated prefill at `350 tok/s`), `prefix-cache-affinity-filter` kept all requests on the warm cached replica `vc7ns` (`0.0 / 4.0..16.0`), achieving **`86.20%` cache hit rate** and **`224.65 tok/s`** aggregate throughput!

## 7. Metric Definitions & How to Interpret Results
- **`client_output_tps` vs. `server_output_tps`**: Both divide total completion tokens (`client_output_tokens` vs. Prometheus `vllm:generation_tokens_total` delta) by `wall_time_seconds`. In all 15 trials of `audit-2026-10-22/T05-load-benchmark.json`, `client_output_tokens` and `server_prometheus_output_tokens` matched to the exact token (`80 == 80.0`, `160 == 160.0`, `320 == 320.0`).
- **Continuous Batching Efficiency (`17.93 tok/s` -> `224.65 tok/s`)**: A `12.5x` increase in system output token throughput from `conc=1` to `conc=16` occurs because vLLM batches up to `--max-num-seqs=8` sequences per decode step, reading the `Qwen2.5-0.5B` weights from RAM once per step for all active sequences while only increasing median TTFT from `0.6321s` to `0.8442s`.

## 8. What the Evidence Proves
- Across `15` benchmark trials (`108` total requests), `vllm-openai-cpu:v0.31.0` and `llm-d-router-epp` achieved **`0` errors (`0.0%` error rate)** and scaled output token throughput from **`17.93 ± 0.13 tok/s`** (`conc=1`) to **`224.65 ± 11.14 tok/s`** (`conc=16`).
- Client SSE token counts and server Prometheus `vllm:generation_tokens_total` counters match 100%.

## 9. What the Evidence Does Not Prove
- In `audit-2026-10-22/T05-load-benchmark.json`, because the warm shared prefix left only `~20` uncached suffix tokens per request, `prefix-cache-affinity-filter` kept all requests on the single cached replica (`vc7ns`); multi-replica load distribution of uncached prompts is proven instead in [`T02`](./T02-epp-routing-and-failover.md) (`4 / 6` and `5 / 5`), [`T03`](./T03-approximate-prefix-cache-routing.md) Phase 3 (`2 / 2`), and the initial [`T05-load-benchmark.json`](../../artifacts/test-results/T05-load-benchmark.json) (`7 / 9`).

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- At `concurrency = 16` (`16` requests per trial), `ThreadPoolExecutor` dispatches all 16 requests over the single `kubectl port-forward` TCP stream to Envoy. While sufficient for `224.65 tok/s`, higher concurrency benchmarks in production should run from an in-cluster load-generator Pod to eliminate `kubectl port-forward` multiplexing overhead.

## 11. Exact Historical Evidence Paths
- Primary Audited Run (3 repetitions per level, constant `max_tokens=20`): [`artifacts/test-results/audit-2026-10-22/T05-load-benchmark.json`](../../artifacts/test-results/audit-2026-10-22/T05-load-benchmark.json)
- Initial Baseline Run (longer uncached suffix showing `7 / 9` multi-replica spill): [`artifacts/test-results/T05-load-benchmark.json`](../../artifacts/test-results/T05-load-benchmark.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
python3 scripts/benchmark_runner.py --tests T05 --output-dir artifacts/test-results/manual-recheck
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires `llm-d-router` in `optimized-baseline` mode and `2` Ready vLLM Pods.
- **Safety & Cluster Impact**: Non-disruptive; drives CPU utilization on `c3-standard-22` for ~45 seconds across 15 benchmark batches.

## 14. Concise Conclusion
`T05` passed with `0%` errors across all 15 trials (`conc = 1..16`), demonstrating linear-to-near-linear continuous batching throughput scaling (`17.93 ± 0.13 tok/s` to `224.65 ± 11.14 tok/s`) and exact client-vs-Prometheus token accounting on CPU.

---

**Previous Test**: [**`T04 — Precise Prefix-Cache Routing`**](./T04-precise-prefix-cache-routing.md) | **Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T06 — Flow Control & Priority Bands (A/B Test)`**](./T06-flow-control-ab.md)
