# T12 — Sustained Overload, Bounded Queueing, and Post-Burst Recovery

## 1. Overview

**T12 (`Sustained Overload, Bounded Queueing, and Post-Burst Recovery`)** stress-tests the `llm-d` Flow Control layer under an extreme concurrency burst (`18` simultaneous `best-effort-traffic` requests against `2` CPU vLLM replicas configured with `maxConcurrency: 2` per pod and a bounded queue of `maxRequests: "6"`), and then verifies that the system drains cleanly to `0` running requests and serves subsequent normal traffic without restarts or latency degradation.

| Metadata | Value |
| :--- | :--- |
| **Test ID** | `T12` |
| **Category** | Overload Protection, Queueing & Recovery |
| **Primary Script** | [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) (`run_t12`) |
| **Supporting Manifests** | [`deploy/llm-d/flow-control-values.yaml`](../../deploy/llm-d/flow-control-values.yaml), [`deploy/llm-d/objectives.yaml`](../../deploy/llm-d/objectives.yaml) |
| **Measured Status** | **PASS** |

---

## 2. Why This Test Exists

While [`T06`](T06-flow-control-ab.md) compares Flow Control ON vs OFF at `concurrency=8` and checks priority differentiation across `premium-traffic` (`priority: 100`) and `best-effort-traffic` (`priority: -10`), production reliability engineering requires proving three additional invariants under deeper saturation (`concurrency=18`):

1. **Exact Slot Accounting**: When `18` concurrent `best-effort-traffic` requests arrive against `4` active execution slots (`2` pods × `maxConcurrency: 2`) plus `6` queue slots (`maxRequests: 6`), does the EPP admit/complete `10` requests (`HTTP 200`) and fast-reject the remaining `8` requests (`HTTP 429`)?
2. **Zero Crash / Zero 5xx Guarantee**: Does the burst cause any `HTTP 500/502/503/504` errors or container restarts (`restartCount` increase)?
3. **Post-Burst Recovery**: Once the `18`-request burst completes, do all queued and running slots drain back to `0.0`, and do subsequent sequential requests recover their baseline sub-second TTFT (`~0.62s`)?

---

## 3. Relevant Architecture and Components

```mermaid
flowchart LR
    Burst["18 Concurrent Requests\nx-llm-d-inference-objective:\nbest-effort-traffic (priority: -10)"] --> GW["Envoy Proxy Sidecar"]
    GW <-->|"ext_proc"| FC["EPP Flow Controller\n4 Active Slots (2 pods x 2)\n+ 6 Queue Slots (maxRequests: 6)"]
    FC -->|"8 Excess Requests (> 10 total)"| Shed["Immediate HTTP 429\np50 Latency: 0.7638s"]
    FC -->|"4 Active + 6 Queued = 10 Admitted"| Pods["2x vLLM Decode Pods\nHTTP 200 OK (10/10)\n0 5xx Errors, 0 Restarts"]
    Pods --> Drain["Post-Burst Recovery Check\nvllm:num_requests_running == 0.0\n4/4 Probes HTTP 200 (p50 TTFT: 0.6194s)"]
```

---

## 4. Files, Manifests, and Code Involved

| File Path | Role in T12 |
| :--- | :--- |
| [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) | Implements `run_t12()`. |
| [`deploy/llm-d/flow-control-values.yaml`](../../deploy/llm-d/flow-control-values.yaml) | Configures `flowControl` with `maxConcurrency: 2` per endpoint and `maxRequests: 6` for `priority: -10`. |
| [`deploy/llm-d/objectives.yaml`](../../deploy/llm-d/objectives.yaml) | Defines `InferenceObjective/best-effort-traffic` (`priority: -10`). |
| [`artifacts/test-results/audit-2026-10-22/T12-overload-queueing-recovery.json`](../../artifacts/test-results/audit-2026-10-22/T12-overload-queueing-recovery.json) | Raw JSON evidence for the 18-request burst and 4-request recovery probe. |

---

## 5. Prerequisites and Initial State

- `2` Ready vLLM decode pods (`flh2j` and `mjlnt`) with `restarts_before == 0`.
- `llm-d-router` upgraded to [`deploy/llm-d/flow-control-values.yaml`](../../deploy/llm-d/flow-control-values.yaml) and [`deploy/llm-d/objectives.yaml`](../../deploy/llm-d/objectives.yaml) applied.

---

## 6. Test Procedure (Step-by-Step)

1. **Enable Flow Control Overlay**:
   - Upgrade `llm-d-router` with `deploy/llm-d/flow-control-values.yaml` and apply `deploy/llm-d/objectives.yaml`.
2. **Record Pre-Burst Pod Restart Count**:
   - Query `kubectl get pods -l llm-d.ai/inference-serving=true -o json` and sum `restartCount` across all vLLM containers (`restarts_before = 0`).
3. **Launch 18-Request Concurrent Burst**:
   - Dispatch `18` simultaneous streaming requests (`ThreadPoolExecutor(max_workers=18)`) with header `x-llm-d-inference-objective: best-effort-traffic`, `max_tokens: 32`, `"stream": true`.
   - Record HTTP status codes (`200` vs `429` vs `5xx`), TTFT for `200` responses, and rejection latency for `429` responses.
4. **Execute Post-Burst Recovery Verification**:
   - Wait `3s` after the burst finishes.
   - Send `4` sequential recovery requests (`max_tokens: 16`) and verify `4/4` return `HTTP 200` with sub-second TTFT.
5. **Verify Queue Drain and Zero Restarts**:
   - Scrape `/metrics` on both vLLM pods to verify `vllm:num_requests_running == 0.0` and `vllm:num_requests_waiting == 0.0`.
   - Re-query pod `restartCount` (`restarts_after == 0`).
6. **Restore Baseline**:
   - Restore `deploy/llm-d/router-values.yaml`.

---

## 7. Commands Executed

```bash
python3 scripts/benchmark_runner.py \
  --namespace llm-d-cpu-lab \
  --tests T12 \
  --output-dir artifacts/test-results/audit-2026-10-22
```

---

## 8. Expected Behavior

- **Exact Capacity Bound (`4 Active + 6 Queued = 10 Admitted, 8 Shed`)**:
  - `2` ready vLLM pods × `maxConcurrency: 2` = `4` requests immediately dispatched to vLLM.
  - `priority: -10` queue (`maxRequests: "6"`) buffers `6` additional requests inside EPP and dispatches them as the first `4` complete.
  - The remaining `18 - 10 = 8` requests exceed `maxRequests: "6"` and are immediately rejected with `HTTP 429 Too Many Requests`.
- **Zero `5xx` Errors and Zero Pod Restarts**: `status_5xx == 0` and `restarts_after == restarts_before == 0`.
- **Clean Post-Burst Recovery**: `4/4` post-burst probes succeed (`HTTP 200`) with `p50` TTFT `< 1.0s`, and `vllm_running_after_recovery == 0.0`.

---

## 9. Actual Measured Results

From [`artifacts/test-results/audit-2026-10-22/T12-overload-queueing-recovery.json`](../../artifacts/test-results/audit-2026-10-22/T12-overload-queueing-recovery.json):

### Phase 1: 18-Request Overload Burst (`best-effort-traffic`, `priority: -10`)

| Metric | Measured Value |
| :--- | :--- |
| **Burst Concurrency** | `18` simultaneous requests (`max_tokens=32`) |
| **Admitted & Completed (`HTTP 200`)** | **`10`** (`4` active slots + `6` queued slots) |
| **Shed via Load Shedding (`HTTP 429`)** | **`8`** (`18 - 10 = 8` excess requests) |
| **Server Errors (`HTTP 5xx`)** | **`0`** (`other_errors: {}`) |
| **Total Burst Wall Time** | `9.085 s` |
| **Admitted (`HTTP 200`) TTFT `p50` / `p95`** | `3.5042 s` / `6.3342 s` (includes bounded EPP queue wait time) |
| **Rejected (`HTTP 429`) Fast-Fail Latency `p50` / `p95`** | **`0.7638 s`** / `0.9163 s` |

### Phase 2: Post-Burst Recovery & Health Verification

| Metric | Measured Value |
| :--- | :--- |
| **Recovery Probes (`4` sequential requests)** | **`4 / 4` succeeded (`HTTP 200`)** |
| **Recovery TTFT `p50` / `p95`** | **`0.6194 s`** / `0.9114 s` (baseline sub-second latency restored!) |
| **`vllm_running_after_recovery`** | **`0.0`** |
| **`vllm_waiting_after_recovery`** | **`0.0`** |
| **Pod Restarts (`restarts_before` -> `restarts_after`)** | **`0` -> `0`** |

---

## 10. Evidence Artifacts

- [`artifacts/test-results/audit-2026-10-22/T12-overload-queueing-recovery.json`](../../artifacts/test-results/audit-2026-10-22/T12-overload-queueing-recovery.json)

---

## 11. Technical Analysis and Interpretation

1. **Deterministic Slot Accounting (`4 + 6 = 10` vs `8`)**:
   - `T12` provides textbook verification of how `llm-d` Flow Control combines per-endpoint concurrency limits (`maxConcurrency: 2` × `2` pods = `4` in-flight slots) with priority-band queue depths (`maxRequests: "6"`). Exactly `10` requests were served to completion (`HTTP 200`) and `8` were shed (`HTTP 429`).
2. **Queueing Latency vs Execution Latency**:
   - The `10` admitted requests arrived in two waves inside vLLM: the first `4` started immediately, while the `6` queued requests waited in the EPP priority queue until slots opened, producing a `p50` TTFT of `3.5042s` and a `p95` TTFT of `6.3342s`.
   - Meanwhile, the `8` shed requests failed fast (`0.7638s` `p50`) without consuming a single CPU instruction on the vLLM decode pods.
3. **Instantaneous Recovery**:
   - Within `3s` of the burst completing, the `4` sequential recovery probes achieved a `0.6194s` `p50` TTFT—identical to the unloaded [`T01`](T01-model-serving.md) baseline (`0.6114s`)—proving that bounded queueing prevents state corruption or lingering thread-pool starvation in vLLM CPU.

---

## 12. Pass/Fail Criteria

| Criterion | Requirement | Measured Value | Result |
| :--- | :--- | :--- | :---: |
| **Deterministic Shedding (`HTTP 429`)** | `status_429 > 0` | `8` shed (`HTTP 429`) | **PASS** |
| **Admitted Requests Succeed (`HTTP 200`)** | `status_200 == 10` (`4` active + `6` queued) | `10` succeeded (`HTTP 200`) | **PASS** |
| **Zero `5xx` Errors & Zero Pod Restarts** | `other_errors == {}` and `restarts_after == 0` | `0` errors, `0` restarts | **PASS** |
| **Post-Burst Recovery (`4/4` OK & Queue Drained)** | `recovery_passed == 4/4` and `vllm_running == 0.0` | `4/4` OK (`0.6194s` `p50`), `0.0` running | **PASS** |

---

## 13. Limitations and Caveats

- Because all `18` requests are fired simultaneously from `ThreadPoolExecutor(max_workers=18)`, the `8` rejected requests experience `~0.76s` of client-side and `ext_proc` serialization latency before receiving `HTTP 429`.

---

## 14. Related Learning Modules and Tests

- **Learning Modules**:
  - [`09-flow-control-and-overload.md`](../learning/09-flow-control-and-overload.md)
- **Related Tests**:
  - [`T05-load-and-concurrency.md`](T05-load-and-concurrency.md)
  - [`T06-flow-control-ab.md`](T06-flow-control-ab.md)
