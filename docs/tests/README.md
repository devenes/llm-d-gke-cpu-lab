# `llm-d` CPU-Only GKE Lab: Individual Test Catalog (`T00`–`T15`)

This directory contains the complete technical documentation for each of the **sixteen verification and benchmark scenarios (`T00`–`T15`)** executed against our CPU-only `llm-d` deployment on Google Kubernetes Engine (`llm-d-cpu-lab` in `us-west4-a`).

Every test document follows a rigorous 14-section structure covering its learning objectives, hypothesis, infrastructure components, configuration, runner execution flow, observed metrics from the preserved JSON artifacts, metric definitions, what the evidence proves and does not prove, caveats and measurement biases, exact historical evidence paths, future operator reproduction commands, cluster safety impact, and conclusion.

---

## 1. Preserved Historical Evidence Directories

All test evidence is stored locally in immutable, timestamped directories under [`artifacts/test-results/`](../../artifacts/test-results/):

1. **Primary Audited Full Suite (`T00`–`T15`)**: [`artifacts/test-results/audit-2026-10-22/`](../../artifacts/test-results/audit-2026-10-22/summary.json)
2. **Final Gap-Closure Audit (`T00`, `T08`, `T09`, `T10`, `T11`, `T14`, `T15`)**: [`artifacts/test-results/gap-closure-2026-10-23/`](../../artifacts/test-results/gap-closure-2026-10-23/summary.json)
3. **Clean Subset Reproducibility Runs (`T00`–`T04`)**:
   - [`artifacts/test-results/repro-2026-10-22/`](../../artifacts/test-results/repro-2026-10-22/summary.json)
   - [`artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/`](../../artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/summary.json)
4. **Pre-Audit Baseline Snapshot & Initial `T00`–`T09` Artifacts**:
   - [`artifacts/test-results/baseline-2026-10-22/`](../../artifacts/test-results/baseline-2026-10-22/)
   - [`artifacts/test-results/`](../../artifacts/test-results/summary.json) (root initial run)

---

## 2. Complete Test Catalog & Results Summary (`T00`–`T15`)

Every test reports two orthogonal status dimensions:
- **`execution_status`**: Whether the test script/runner and diagnostic probes executed without harness errors (`PASS` / `FAIL`).
- **`capability_status`** (and overall **`status`**): Whether the underlying `llm-d` or Kubernetes capability is supported and verified on this CPU-only platform (`PASS`, `NOT_SUPPORTED`, `NOT_APPLICABLE`, or `BLOCKED`).

| Test ID | Dedicated Test Document | Overall Status | Exec Status | Capability Status | Router Mode Used | Summary of Verified Result |
|---|---|---|---|---|---|---|
| **`T00`** | [**`T00-preflight.md`**](./T00-preflight.md) | **`PASS`** | `PASS` | `PASS` | Any (`read-only`) | GKE `1.36.4-gke.1495002` `RUNNING`, `2` CPU nodes (`c3-standard-22` + `e2-standard-4`), `0` GPUs/TPUs, `0` Terraform drift |
| **`T01`** | [**`T01-model-serving.md`**](./T01-model-serving.md) | **`PASS`** | `PASS` | `PASS` | Direct Pod `:8000` | `/v1/models` `200 OK`; `3` non-streaming (`1.08s` p50) + `5` streaming (`0.58s`–`0.62s` p50 TTFT, `38.3`–`40.5 tok/s` decode); `404`/`400` negative checks; `+8.0` Prometheus delta |
| **`T02`** | [**`T02-epp-routing-and-failover.md`**](./T02-epp-routing-and-failover.md) | **`PASS`** | `PASS` | `PASS` | `optimized-baseline` | `10/10` router reqs confirmed `x-went-into-resp-headers: true` (`4 / 6` pod split); label-removal failover proved `0.0` reqs on removed pod & `+4.0` on active pod |
| **`T03`** | [**`T03-approximate-prefix-cache-routing.md`**](./T03-approximate-prefix-cache-routing.md) | **`PASS`** | `PASS` | `PASS` | `optimized-baseline` | Cold seed `0.0%` hit rate (`0.7956s` TTFT); **warm-only `97.62%` hit rate** (`0.6231s` TTFT, `1.28x` speedup); combined `86.72%`; unshared `0.0%` (`2/2` split); alternating `81.35%` |
| **`T04`** | [**`T04-precise-prefix-cache-routing.md`**](./T04-precise-prefix-cache-routing.md) | **`PASS`** | `PASS` | `PASS` | `precise-prefix-cache` | Direct `/v1/completions/render` verified; `2.0` ZMQ subscribers; per-request correlation proved `+1` render call, `+17` block hits, and `+1,088` predicted == `+1,088` actual vLLM hits per warm req |
| **`T05`** | [**`T05-load-and-concurrency.md`**](./T05-load-and-concurrency.md) | **`PASS`** | `PASS` | `PASS` | `optimized-baseline` | 3 repetitions per concurrency (`1, 2, 4, 8, 16`), constant `max_tokens=20`: throughput scaled from **`17.93 ± 0.13 tok/s` to `224.65 ± 11.14 tok/s`** with `0%` errors |
| **`T06`** | [**`T06-flow-control-ab.md`**](./T06-flow-control-ab.md) | **`PASS`** | `PASS` | `PASS` | `optimized-baseline` vs `flow-control` | Condition A (off): `0` `429`s. Condition B (on): `premium` (`pri 100`) `4/4` `200 OK` (`3.32s` p50 TTFT) vs `best-effort` (`pri -10`) `7.18s` p95 TTFT & `2` shed (`429 rejected-saturated`) |
| **`T07`** | [**`T07-scaling-and-recovery.md`**](./T07-scaling-and-recovery.md) | **`PASS`** | `PASS` | `PASS` (`NOT_APPLICABLE` node autoscale) | `optimized-baseline` | Manual pod scaling `1 -> 2 -> 3` on single `c3-standard-22`; **`100%` continuous-traffic availability (`5/5`)** during both active pod deletion and `replicas: 2` rolling update |
| **`T08`** | [**`T08-pd-disaggregation-feasibility.md`**](./T08-pd-disaggregation-feasibility.md) | **`NOT_SUPPORTED`** | `PASS` | `NOT_SUPPORTED` (Control plane `PASS`) | `pd-disaggregation` -> restored | EPP P/D plugins load cleanly on CPU (`PASS`); `vllm-openai-cpu:v0.31.0` lacks `nixl`/`ucx`/`mooncake`/`lmcache` KV-transfer libraries (`NOT_SUPPORTED`) |
| **`T09`** | [**`T09-infrastructure-consistency.md`**](./T09-infrastructure-consistency.md) | **`PASS`** | `PASS` | `PASS` | Any (`read-only`) | `terraform fmt/validate/plan` exit code `0` (`24` state resources); `0` unmanaged GCP forwarding rules/LBs/VPCs; `0` accelerator references |
| **`T10`** | [**`T10-monitoring-and-telemetry.md`**](./T10-monitoring-and-telemetry.md) | **`PASS`** | `PASS` | `PASS` | `optimized-baseline` | Exact `+2.0` probe counter deltas on EPP & vLLM; **`12/12` Cloud Monitoring dashboard metric types** verified active; documented duplicate auto-generated `PodMonitoring` |
| **`T11`** | [**`T11-cache-routing-ablation.md`**](./T11-cache-routing-ablation.md) | **`PASS`** | `PASS` | `PASS` | Basic Service vs Approx vs Precise | 12-request study (`3` prefixes $\times$ `4` rounds): Basic L4 round-robin = **`48.41%` hit rate** (`1.01s` p95 TTFT) vs `llm-d` Approx = **`72.62%`** (`0.695s` p95) vs Precise = **`72.51%`** (`0.683s` p95) |
| **`T12`** | [**`T12-overload-and-recovery.md`**](./T12-overload-and-recovery.md) | **`PASS`** | `PASS` | `PASS` | `flow-control` -> restored | 18-req burst: `10` queued & succeeded (`3.50s` p50 TTFT) + `8` fast-fail `429`s (`0.76s` p50), `0` `5xx`/restarts; post-burst recovery `4/4` at `0.6194s` TTFT |
| **`T13`** | [**`T13-endpoint-and-protocol-resilience.md`**](./T13-endpoint-and-protocol-resilience.md) | **`PASS`** | `PASS` | `PASS` | `optimized-baseline` | Unknown model -> `404`, malformed JSON -> `400`, negative `max_tokens` -> `400`; stream abort released vLLM slot (`running=0.0`); EPP restart recovered `2.0` endpoints (`0.617s` TTFT) |
| **`T14`** | [**`T14-placement-capacity-and-hpa.md`**](./T14-placement-capacity-and-hpa.md) | **`PASS`** | `PASS` | `PASS` | `optimized-baseline` | Verified CPU math (`21,875m` allocatable), empirical `replicas: 3` + `maxSurge: 1` stall (`24,740m` needed), live HPA `2 -> 3 -> 2` rescaling, and decode JIT delay |
| **`T15`** | [**`T15-subset-reproducibility.md`**](./T15-subset-reproducibility.md) | **`PASS`** | `PASS` | `PASS` (Subset `T00`–`T04`) | `optimized-baseline` & `precise` | Clean-directory re-execution of the **core subset `T00`–`T04`** (`5/5` matched `PASS`; explicitly scoped to `T00`–`T04` subset, not full `T00`–`T15` suite) |

---

## 3. Execution Order & Test Dependencies

```mermaid
flowchart LR
  T00["T00: Preflight<br/>(Read-Only)"] --> T01["T01: Smoke Test<br/>(Direct Pod :8000)"]
  T01 --> T02["T02: EPP Routing<br/>& Label Failover"]
  T02 --> T03["T03: Approx Prefix<br/>Cache Routing"]
  T03 --> T04["T04: Precise Prefix<br/>(Helm -> precise-prefix-cache)"]
  T04 --> T05["T05: Concurrency Sweep<br/>(Helm -> optimized-baseline)"]
  T05 --> T06["T06: Flow Control A/B<br/>(Helm -> flow-control)"]
  T06 --> T07["T07: Scaling 1->2->3<br/>Pod Delete & Rollout"]
  T07 --> T08["T08: P/D Probe<br/>(Helm -> pd -> baseline)"]
  T08 --> T09["T09: Infra & Safety<br/>Consistency Check"]
  T09 --> T10["T10: Monitoring &<br/>Cloud Monitoring API"]
  T10 --> T11["T11: 3-Way Cache<br/>Ablation Study"]
  T11 --> T12["T12: Overload Burst<br/>& Recovery"]
  T12 --> T13["T13: Protocol &<br/>Restart Resilience"]
  T13 --> T14["T14: Capacity, Rollout@3,<br/>Quotas & Live HPA"]
  T14 --> T15["T15: Subset Repro<br/>(Re-runs T00-T04)"]
```

- **Why Execution Order Matters**:
  - `T00` and `T01` establish baseline infrastructure and single-Pod health (including `warmup_ready_pods()` to ensure Torch/OneDNN decode JIT compilation is complete before latency tests).
  - Tests `T04`, `T06`, `T08`, `T11`, and `T12` dynamically upgrade the `llm-d-router` Helm release between `optimized-baseline`, `precise-prefix-cache`, `flow-control`, and `pd-disaggregation` values files, always restoring `optimized-baseline` afterward.
  - Tests `T07` and `T14` mutate Deployment replica counts (`1 -> 2 -> 3 -> 2`), trigger rolling updates, or apply/remove `hpa-optional.yaml`, always restoring `replicas: 2` before completing.
  - Consequently, tests `T00`–`T15` must be run **sequentially** (never in parallel against the same namespace).

---

**Back to Learning Guide**: [**`docs/learning/README.md`**](../learning/README.md)  
**Start Reading Test Docs**: [**`T00 — Infrastructure Preflight & CPU-Only Verification`**](./T00-preflight.md)
