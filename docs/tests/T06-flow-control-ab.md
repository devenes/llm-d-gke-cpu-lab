# `T06` — Flow Control and Priority Bands (Audited A/B Comparison)

## 1. Purpose and Learning Objectives
`T06` evaluates `llm-d`'s **Flow Control and Priority-Band Admission** subsystem through a controlled **A/B experiment**:
1. **Condition A (Flow Control Disabled / Unprioritized Baseline)**: Sends a mixed 16-request burst (`12` long batch requests + `4` short interactive requests) against `optimized-baseline` without priority headers.
2. **Condition B (Flow Control Enabled with `InferenceObjective` `v1` Priority Bands)**: Sends the exact same 16-request burst against [`deploy/llm-d/flow-control-values.yaml`](../../deploy/llm-d/flow-control-values.yaml) with `x-llm-d-inference-objective: best-effort-traffic` (`priority: -10`, `maxRequests: "6"`) on the 12 batch requests and `x-llm-d-inference-objective: premium-traffic` (`priority: 100`, `maxRequests: "50"`) on the 4 interactive requests.
3. Demonstrates that under saturation (`concurrency-detector` `maxConcurrency: 2` per Pod = `4` active slots across 2 Pods), Condition B protects `100%` (`4/4`) of `premium-traffic`, prioritizes `premium-traffic` ahead of queued `best-effort-traffic` (`3.32s` `p50` TTFT vs. `7.18s` `p95` TTFT), and deterministically sheds excess `best-effort-traffic` (`2/12`) with **HTTP `429 Too Many Requests`** (`x-llm-d-request-dropped-reason: rejected-saturated`).

## 2. Hypothesis / Question Investigated
- **Question**: When the CPU inference pool is saturated by background batch jobs (`priority: -10`), does enabling `flowControl` with `InferenceObjective` (`llm-d.ai/v1`) protect `100%` of interactive `premium-traffic` (`priority: 100`), dispatch `premium-traffic` ahead of queued batch work, and shed excess batch requests exceeding queue capacity with HTTP `429`?

## 3. Relevant Infrastructure and Components
- **Objectives Manifest**: [`deploy/llm-d/objectives.yaml`](../../deploy/llm-d/objectives.yaml) (`apiVersion: llm-d.ai/v1`, `spec.poolRefs: [{name: llm-d-router}]`):
  - `premium-traffic`: `priority: 100`
  - `standard-traffic`: `priority: 0`
  - `best-effort-traffic`: `priority: -10`
- **Condition A Router Config**: [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml) (`flowControl` feature gate not enabled).
- **Condition B Router Config**: [`deploy/llm-d/flow-control-values.yaml`](../../deploy/llm-d/flow-control-values.yaml) (`featureGates: [flowControl]`, `concurrency-detector` with `maxConcurrency: 2, headroom: 0.0`, `priorityBands` `100` [`maxRequests: "50"`], `0` [`maxRequests: "30"`], `-10` [`maxRequests: "6"`]).
- **Runner Function**: `run_t06()` in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py#L1156-L1290)

## 4. Test Setup and Important Configuration
- **Why `maxConcurrency: 2` per Pod is Configured in `flow-control-values.yaml`**:
  - With `2` vLLM replicas, `maxConcurrency: 2` sets the pool's active concurrency threshold to **`4` simultaneous requests**.
  - Sending `12` concurrent `best-effort-traffic` requests (`max_tokens=48`) immediately fills the `4` active execution slots (`12 - 4 = 8` remaining), fills the `6` queue slots of `priorityBand -10` (`maxRequests: "6"`), and forces the remaining **`2` requests** to be rejected with `HTTP 429` (`rejected-saturated`).
  - Sending `4` `premium-traffic` requests (`max_tokens=8`) `400ms` into the burst tests whether `priorityBand 100` admits all `4` requests (`0` `429`s) and dequeues them ahead of the `6` queued `best-effort` requests.

## 5. Step-by-Step Explanation of What the Test Runner Does
1. Applies [`deploy/llm-d/objectives.yaml`](../../deploy/llm-d/objectives.yaml) (`InferenceObjective` `v1`).
2. **Condition A (`flow_control_disabled`)**:
   - Ensures `llm-d-router` is running `optimized-baseline`.
   - Scrapes EPP `:9090/metrics` before the burst.
   - Dispatches `12` batch requests (`max_tokens=48`) + `4` interactive requests (`max_tokens=8`, delayed `400ms`) concurrently (`ThreadPoolExecutor(max_workers=16)`) without priority headers.
   - Records HTTP `200` vs. `429` counts, `x-llm-d-request-dropped-reason` headers, TTFT `p50`/`p95`, and EPP flow-control counter deltas.
3. **Condition B (`flow_control_enabled`)**:
   - Upgrades `llm-d-router` to `flow-control-values.yaml` and waits for rollout completion.
   - Scrapes EPP `:9090/metrics` before the burst.
   - Dispatches the identical `12` batch + `4` interactive request burst with headers `x-llm-d-inference-objective: best-effort-traffic` (`x-llm-d-inference-fairness-id: tenant-batch`) and `x-llm-d-inference-objective: premium-traffic` (`x-llm-d-inference-fairness-id: tenant-premium`).
   - Scrapes EPP `:9090/metrics` after the burst and verifies all 4 acceptance criteria.

## 6. Observed Results (From Stored Evidence Artifacts)
From [`artifacts/test-results/audit-2026-10-22/T06-flow-control.json`](../../artifacts/test-results/audit-2026-10-22/T06-flow-control.json):

| Metric | Condition A: Flow Control Disabled (`optimized-baseline`) | Condition B: Flow Control Enabled (`flow-control`) |
|---|---|---|
| **Overall Test Status** | **`PASS`** | **`PASS`** |
| **Priority Headers Enabled** | `false` (`priority: 0`) | `true` (`priority: 100` vs. `-10`) |
| **Premium (`priority: 100`) Sent / Succeeded (`200`) / Shed (`429`)** | `4` / `4` / `0` | **`4` / `4` / `0` (`100%` protected)** |
| **Best-Effort (`priority: -10`) Sent / Succeeded (`200`) / Shed (`429`)** | `12` / `12` / `0` | **`12` / `10` / `2` (`2` shed with `HTTP 429`)** |
| **Dropped Reason Header (`x-llm-d-request-dropped-reason`)** | `[]` | **`["rejected-saturated"]`** |
| **Premium TTFT `p50` / `p95` (`s`)** | `0.7490s` / `0.7642s` | **`3.3214s` / `3.3601s`** (`2.14x` faster than Best-Effort `p95`) |
| **Best-Effort TTFT `p50` / `p95` (`s`)** | `0.8367s` / `0.9391s` | **`4.2660s` / `7.1840s`** |
| **Premium Output Tokens Total** | `32` (`4 * 8`) | `32` (`4 * 8`) |
| **Best-Effort Output Tokens Total** | `576` (`12 * 48`) | `480` (`10 * 48`) |
| **EPP `priority_100_dispatched` $\Delta$** | `0.0` | **`+4.0`** |
| **EPP `priority_neg10_dispatched` $\Delta$** | `0.0` | **`+12.0`** (`10` dispatched + `2` rejected at enqueue) |
| **EPP `rejected_capacity_total` $\Delta$** | `0.0` | **`+2.0`** |

## 7. Metric Definitions & How to Interpret Results
- **Why Condition B Shed Exactly `2` Best-Effort Requests (`10` Succeeded, `2` Rejected with `429`)**:
  - Pool active concurrency = $2 \text{ Pods} \times 2 \text{ maxConcurrency} = 4$ requests.
  - Priority `-10` queue limit = `maxRequests: "6"`.
  - Total admissible simultaneous `best-effort` requests = $4 \text{ (running)} + 6 \text{ (queued)} = 10$.
  - Out of `12` concurrent `best-effort` requests, `10` were admitted and **`12 - 10 = 2` were immediately shed with HTTP `429` (`rejected-saturated`)** (`rejected_capacity_total: +2.0`).
- **Why Condition B TTFT Is Higher Than Condition A (`3.32s` vs. `0.75s`)**:
  - In Condition A (`flowControl` disabled), all 16 requests bypassed router queueing and entered vLLM's internal batch (`--max-num-seqs=8` per pod = `16` slots across 2 pods), so prefill ran concurrently for all 16 requests.
  - In Condition B, `maxConcurrency: 2` throttled each vLLM pod to `2` active requests at a time so we could test router-level saturation queueing on a 16-request burst. Because the first `4` batch requests (`48` output tokens each $\approx 2.6\text{s}$ decode time) were already running on the pods when the `4` `premium` requests arrived `400ms` later, the `premium` requests waited `~2.6s` for those 4 running slots to finish, **jumped ahead of all 6 queued batch requests**, and achieved **`3.3214s` `p50` / `3.3601s` `p95` TTFT**, while the queued batch requests waited until last (**`7.1840s` `p95` TTFT**).

## 8. What the Evidence Proves
- `llm-d`'s `flowControl` feature gate, `concurrency-detector`, and `InferenceObjective` (`llm-d.ai/v1`) priority bands enforce deterministic queue bounds (`4 + 6 = 10` admitted, `2` shed with `429 rejected-saturated`), protect `100%` of `premium-traffic` (`4/4`), and dispatch queued `priority: 100` traffic ahead of queued `priority: -10` traffic.

## 9. What the Evidence Does Not Prove
- `T06` does not prove mid-generation preemption inside vLLM: `flowControl` operates at the router admission/dispatch boundary before a request is sent to vLLM.

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- Setting `maxConcurrency: 2` in `flow-control-values.yaml` is intentionally lower than vLLM's `--max-num-seqs=8` so saturation can be triggered reliably with a small 16-request client burst on CPU.

## 11. Exact Historical Evidence Paths
- Primary Audited Run (A/B Comparison): [`artifacts/test-results/audit-2026-10-22/T06-flow-control.json`](../../artifacts/test-results/audit-2026-10-22/T06-flow-control.json)
- Initial Baseline Run: [`artifacts/test-results/T06-flow-control.json`](../../artifacts/test-results/T06-flow-control.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
python3 scripts/benchmark_runner.py --tests T06 --output-dir artifacts/test-results/manual-recheck
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires [`deploy/llm-d/objectives.yaml`](../../deploy/llm-d/objectives.yaml) applied in `llm-d-cpu-lab`.
- **Safety & Cluster Impact**: Upgrades `llm-d-router` from `optimized-baseline` to `flow-control` during Condition B (subsequent tests restore `optimized-baseline`).

## 14. Concise Conclusion
`T06` passed, proving via controlled A/B comparison that `llm-d` Flow Control + `InferenceObjective` (`v1`) protects `100%` of `premium-traffic` (`priority: 100`), prioritizes it ahead of queued `best-effort-traffic` (`3.32s` vs. `7.18s` `p95` TTFT), and sheds excess batch load with HTTP `429` (`rejected-saturated`).

---

**Previous Test**: [**`T05 — Load-Aware Concurrency Benchmark`**](./T05-load-and-concurrency.md) | **Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T07 — Pod Scaling, Rollout & Recovery`**](./T07-scaling-and-recovery.md)
