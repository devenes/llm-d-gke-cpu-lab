# Experimental Audit, Verification & Benchmark Results (`T00`–`T15`)

This document records the methodology, independent engineering audit findings, commands executed, and empirical results for all sixteen verification scenarios (`T00`–`T15`) executed against the live CPU-only `llm-d` deployment on Google Kubernetes Engine (`llm-d-cpu-lab`, `us-west4-a`).

## Artifact Directories (Historical Preservation)

All test runs write to dedicated, timestamped directories rather than overwriting historical evidence:
- **Baseline Pre-Audit Snapshot**: [`artifacts/test-results/baseline-2026-10-22/`](artifacts/test-results/baseline-2026-10-22/) (includes original `T00`–`T09` artifacts in `original-artifacts-backup/` plus live cluster/Terraform/GCP state snapshots).
- **Primary Audited Run (`T00`–`T15`)**: [`artifacts/test-results/audit-2026-10-22/summary.json`](artifacts/test-results/audit-2026-10-22/summary.json)
- **Clean Subset Reproducibility Run (`T15`: `T00`–`T04`)**: [`artifacts/test-results/repro-2026-10-22/summary.json`](artifacts/test-results/repro-2026-10-22/summary.json)
- **Final Gap-Closure Audit Run (`T00`, `T08`, `T09`, `T10`, `T11`, `T14`, `T15`)**: [`artifacts/test-results/gap-closure-2026-10-23/summary.json`](artifacts/test-results/gap-closure-2026-10-23/summary.json)

---

## 1. Audited Test Matrix (`T00`–`T15`)

Every test reports two dimensions:
- **`execution_status`**: Whether the test harness and probes executed cleanly (`PASS` / `FAIL`).
- **`capability_status`** (and overall **`status`**): Whether the underlying `llm-d` / GKE capability is supported and verified on this CPU-only topology (`PASS`, `NOT_SUPPORTED`, `NOT_APPLICABLE`, or `BLOCKED`).

| Test ID | Test Name | Original Status | Audited Status | Exec Status | Capability Status | Primary Audited Artifact | Key Empirical Finding |
|---|---|---|---|---|---|---|---|
| **`T00`** | Infrastructure Preflight & CPU-Only Verification | `PASS` | **`PASS`** | `PASS` | `PASS` | [`T00-preflight.json`](artifacts/test-results/audit-2026-10-22/T00-preflight.json) | GKE `1.36.4-gke.1495002` `RUNNING`, `2` CPU nodes (`c3-standard-22` + `e2-standard-4`), `0` GPUs/TPUs attached; source scan scoped to repo files |
| **`T01`** | CPU Model Serving Smoke Test (Steady-State) | `PASS` | **`PASS`** | `PASS` | `PASS` | [`T01-smoke-test.json`](artifacts/test-results/audit-2026-10-22/T01-smoke-test.json) | 3 non-streaming (`1.09s` p50) + 5 streaming (`0.6196s` p50 TTFT, `24.6ms` ITL, `40.48 tok/s` decode); `404`/`400` negative tests; Prometheus delta = `+8.0` |
| **`T02`** | Two Replicas & EPP Routing (Per-Pod Failover) | `PASS` | **`PASS`** | `PASS` | `PASS` | [`T02-epp-routing.json`](artifacts/test-results/audit-2026-10-22/T02-epp-routing.json) | 10 router requests (`x-went-into-resp-headers: true`, `6 / 4` split) vs 10 basic K8s Service requests; label removal failover proved `0.0` delta on removed pod & `+4.0` on active pod |
| **`T03`** | Prefix-Cache-Aware Routing (Approximate Indexer) | `PASS` | **`PASS`** | `PASS` | `PASS` | [`T03-prefix-cache-routing.json`](artifacts/test-results/audit-2026-10-22/T03-prefix-cache-routing.json) | Cold hit rate `0%` (`0.7956s` TTFT); **warm-only hit rate `97.62%`** (`8,192 / 8,392` tokens, `0.6231s` p50 TTFT, `1.28x` speedup); combined cold+warm `86.72%`; alternating prefixes `81.35%` |
| **`T04`** | Precise Prefix-Cache Routing (Correlated ZMQ + Render) | `PASS` | **`PASS`** | `PASS` | `PASS` | [`T04-precise-prefix-cache.json`](artifacts/test-results/audit-2026-10-22/T04-precise-prefix-cache.json) | Per-request correlation: cold seed admitted `36` KV blocks via ZMQ; each warm request triggered `+1` render call, `+17` KV block lookup hits, and `+1,088` predicted cached tokens == `+1,088` actual vLLM hits |
| **`T05`** | Load-Aware Routing & Concurrency Benchmark (3 Reps) | `PASS` | **`PASS`** | `PASS` | `PASS` | [`T05-load-benchmark.json`](artifacts/test-results/audit-2026-10-22/T05-load-benchmark.json) | 3 repetitions per concurrency (`1, 2, 4, 8, 16`), consistent `max_tokens=20`: throughput scaled from **`17.93 ± 0.13 tok/s` to `224.65 ± 11.14 tok/s`** with `0%` errors; plus short vs long prompt profiles |
| **`T06`** | Flow Control & Priority Bands (A/B Comparison) | `PASS` | **`PASS`** | `PASS` | `PASS` | [`T06-flow-control.json`](artifacts/test-results/audit-2026-10-22/T06-flow-control.json) | Condition A (disabled): `0` `429`s, `0` priority dispatches. Condition B (enabled): `premium-traffic` (`pri 100`) `4/4` `200 OK` (`3.32s` p50 TTFT) vs `best-effort` (`pri -10`) `7.18s` p95 TTFT & `2` shed with HTTP `429` (`rejected-saturated`) |
| **`T07`** | Pod Scaling, Continuous-Traffic Rollout & Recovery | `PASS` | **`PASS`** | `PASS` | `PASS` (`NOT_APPLICABLE` node autoscale) | [`T07-scaling-recovery.json`](artifacts/test-results/audit-2026-10-22/T07-scaling-recovery.json) | Pod scaling `1 -> 2 -> 3` on single `c3-standard-22` node (`18/21.875` vCPU); **`100%` request availability (`5/5`)** during both active pod deletion and `maxUnavailable: 0` rolling update |
| **`T08`** | Prefill/Decode (P/D) Disaggregation CPU Feasibility | `PASS` *(reclassified)* | **`NOT_SUPPORTED`** | `PASS` | `NOT_SUPPORTED` (Control plane `PASS`) | [`T08-pd-feasibility.json`](artifacts/test-results/audit-2026-10-22/T08-pd-feasibility.json) | Fixed `KVConnectorFactory` probe bug; verified EPP P/D control-plane plugins load on CPU (`PASS`), while `vllm-openai-cpu:v0.31.0` data-plane lacks `nixl`/`ucx`/`mooncake`/`lmcache` (`NOT_SUPPORTED`) |
| **`T09`** | Infrastructure Consistency & Live GCP Inventory Audit | `PASS` | **`PASS`** | `PASS` | `PASS` | [`T09-consistency-safety.json`](artifacts/test-results/audit-2026-10-22/T09-consistency-safety.json) | `terraform plan` exit code `0` (`24` state resources), `0` unmanaged GCP load balancers/routers/VPCs, `0` accelerator violations, internal `ClusterIP` Services only |
| **`T10`** | Monitoring & Cloud Monitoring TimeSeries Verification | *New* | **`PASS`** | `PASS` | `PASS` | [`T10-monitoring-telemetry.json`](artifacts/test-results/audit-2026-10-22/T10-monitoring-telemetry.json) | Verified exact `+2.0` probe counter delta in EPP & vLLM; verified all 12 Cloud Monitoring dashboard metric types return active `timeSeries`; documented duplicate GKE auto-monitoring `PodMonitoring` |
| **`T11`** | 3-Way Cache Routing Ablation Study | *New* | **`PASS`** | `PASS` | `PASS` | [`T11-cache-routing-ablation.json`](artifacts/test-results/audit-2026-10-22/T11-cache-routing-ablation.json) | 3 prefixes x 4 rounds (`12` reqs): Basic L4 round-robin = **`48.41%` hit rate** (`1.01s` warm p95 TTFT) vs `llm-d` Approx = **`72.62%` hit rate** (`0.695s` p95 TTFT) vs `llm-d` Precise = **`72.51%` hit rate** (`0.683s` p95 TTFT) |
| **`T12`** | Overload, Queueing, Shedding & Post-Burst Recovery | *New* | **`PASS`** | `PASS` | `PASS` | [`T12-overload-queueing-recovery.json`](artifacts/test-results/audit-2026-10-22/T12-overload-queueing-recovery.json) | 18-request overload burst: `10` `200 OK` (`3.50s` p50 TTFT) + `8` fast-fail `429`s (`0.76s` p50), `0` `5xx`/restarts; post-burst recovery `4/4` at `0.6194s` TTFT with in-flight gauges drained to `0.0` |
| **`T13`** | Endpoint & Protocol Resilience | *New* | **`PASS`** | `PASS` | `PASS` | [`T13-endpoint-protocol-resilience.json`](artifacts/test-results/audit-2026-10-22/T13-endpoint-protocol-resilience.json) | Unknown model -> `404`, malformed JSON -> `400`, negative `max_tokens` -> `400`; mid-stream client disconnect released vLLM slot (`num_requests_running = 0.0`); EPP restart recovered `2.0` endpoints (`0.617s` TTFT) |
| **`T14`** | Node Placement, Capacity Math, `maxReplicas: 3` Rollout & Live HPA | *New* | **`PASS`** | `PASS` | `PASS` | [`T14-placement-capacity-validation.json`](artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json) | Live HPA scale-up `2 -> 3` (`83%`–`94%` CPU) & scale-down `3 -> 2` (`1%`–`9%` CPU); rolling update at `replicas: 3` + `maxSurge: 1` proven blocked on a single `c3-standard-22` node (`24,740m > 21,875m`) |
| **`T15`** | Core Routing & Preflight Subset Reproducibility (`T00`–`T04`) | *New* | **`PASS`** | `PASS` | `PASS` (Subset `T00`–`T04`) | [`T15-reproducibility.json`](artifacts/test-results/gap-closure-2026-10-23/T15-reproducibility.json) | Re-executed core subset `T00`–`T04` into clean directory (`5/5` matched `PASS`); explicitly scoped to `T00`–`T04` subset |

---

## 2. Detailed Audit Findings & Empirical Results

### `T00` — Infrastructure and CPU-Only Preflight
- **Artifact**: [`T00-preflight.json`](artifacts/test-results/audit-2026-10-22/T00-preflight.json)
- **Audit Corrections**:
  - Updated [`scripts/preflight.sh`](scripts/preflight.sh) to accept `--output-dir` / `ARTIFACTS_DIR` and restrict static accelerator scans strictly to `infra/terraform/*.tf` and `deploy/` YAML manifests while querying live GKE node pools and Kubernetes Node `status.capacity` / `status.allocatable`.
- **Empirical Evidence**:
  - Cluster `llm-d-cpu-lab` (`v1.36.4-gke.1495002`) in `us-west4-a`, `accelerator_count: 0`.
  - Nodes:
    - `gke-llm-d-cpu-lab-cpu-inference-pool-b8d9470b-ghm4`: `c3-standard-22`, `22` vCPU (`21,875m` allocatable), `0` GPUs/TPUs.
    - `gke-llm-d-cpu-lab-system-pool-474f1281-ghxf`: `e2-standard-4`, `4` vCPU (`3,920m` allocatable), `0` GPUs/TPUs.

---

### `T01` — CPU Model Serving Smoke Test (Audited Steady-State)
- **Artifact**: [`T01-smoke-test.json`](artifacts/test-results/audit-2026-10-22/T01-smoke-test.json)
- **Audit Corrections**:
  - Separated one-time Torch/OneDNN dynamic decode graph JIT compilation (`~90s` on a newly started container's first token generation) from steady-state latency.
  - Expanded from a single request to **3 non-streaming** + **5 streaming** completions, added negative error-handling checks (`404` unknown model, `400` malformed JSON), and verified exact vLLM Prometheus counter deltas (`+8.0`).
- **Empirical Evidence**:
  - `/v1/models`: HTTP `200 OK` (`0.5698s`), discovered `Qwen/Qwen2.5-0.5B-Instruct` (`max_model_len: 2048`).
  - **Non-Streaming (`n=3`, `max_tokens=20`)**: `1.0933s` p50 (`1.1235s` p95).
  - **Streaming (`n=5`, `max_tokens=32`)**:
    - **TTFT**: `0.6196s` p50 (`0.6305s` p95, `0.6203s` mean)
    - **Mean ITL**: `0.0246s` (`24.6ms/token`)
    - **Decode Throughput**: **`40.48 tokens/sec`** (`23.22 tok/s` end-to-end including TTFT)
  - **Negative Checks**: Unknown model -> HTTP `404`; malformed JSON -> HTTP `400`.
  - **Prometheus Counter Delta**: `vllm_request_success_delta = +8.0` (exact match for `3 + 5` valid requests).

---

### `T02` — Two Replicas and EPP Routing (With Per-Pod Failover Proof)
- **Artifact**: [`T02-epp-routing.json`](artifacts/test-results/audit-2026-10-22/T02-epp-routing.json)
- **Audit Corrections**:
  - Verified Envoy `ext_proc` response header (`x-went-into-resp-headers: true`) on all `10` router requests (`10/10`) and compared against `10` requests through `svc/experimental-small-vllm-vllm-basic-service` (`0/10` `ext_proc` headers).
  - Captured **per-Pod** `vllm:request_success_total` deltas during the endpoint-removal failover test to prove the unlabeled Pod received `0.0` requests.
- **Empirical Evidence**:
  - **Router Path (`10` unique requests)**: `10/10` HTTP `200`, `10/10` `ext_proc_header_present`, `0.665s` p50 TTFT, distributed **`4.0` to `87nlp` and `6.0` to `vc7ns`**.
  - **Basic K8s Service Path (`10` requests via `kubectl port-forward svc/...`)**: `10/10` HTTP `200`, `0/10` `ext_proc_header_present`, pinned **`0.0` to `87nlp` and `10.0` to `vc7ns`** (demonstrating that `kubectl port-forward svc/...` pins to a single pod without L7 scheduling).
  - **Failover Proof**: Removed `llm-d.ai/guide` label from `87nlp` -> `llm_d_epp_ready_endpoints` dropped `2.0 -> 1.0` -> sent `4` requests -> **`87nlp` delta = `0.0`, `vc7ns` delta = `+4.0`** (`0` errors) -> restored label -> `ready_endpoints` returned to `2.0`.

---

### `T03` — Prefix-Cache-Aware Routing (Cold vs. Warm vs. Distinct vs. Alternating)
- **Artifact**: [`T03-prefix-cache-routing.json`](artifacts/test-results/audit-2026-10-22/T03-prefix-cache-routing.json)
- **Audit Corrections**:
  - Previously, `T03` combined the `1` cold request (`0` hits) with the `8` warm requests (`6,144` hits) into a single aggregate hit rate (`83.71%`).
  - Audited `T03` reports separate **Phase 1 (Cold)**, **Phase 2 (Warm-Only vs. Combined)**, **Phase 3 (4 Distinct Unshared Prefixes)**, and **Phase 4 (6 Alternating Shared Prefixes A & B)** metrics.
- **Empirical Evidence**:

| Phase | Requests | Queries Delta (Tokens) | Hits Delta (Tokens) | Prefix Cache Hit Rate | TTFT p50 (s) | Replica Split (`87nlp` / `vc7ns`) |
|---|---|---|---|---|---|---|
| **Phase 1: Cold Seed (Prefix A)** | `1` | `1,054` | `0` | **`0.00%`** | `0.7956` | `0 / 1` |
| **Phase 2: Warm Prefix A (Warm-Only)** | `8` | `8,392` | `8,192` | **`97.62%`** | **`0.6231`** (`1.28x` speedup) | `0 / 8` |
| **Phase 2: Combined (Cold + Warm)** | `9` | `9,446` | `8,192` | **`86.72%`** | `0.6231` | `0 / 9` |
| **Phase 3: Distinct Unshared Prefixes** | `4` | `4,848` | `0` | **`0.00%`** | `1.0887` | `2 / 2` |
| **Phase 4: Alternating Prefix A & B** | `6` | `6,294` | `5,120` | **`81.35%`** | `0.6231` | `0 / 6` |

---

### `T04` — Precise Prefix-Cache Routing (Request-Level Correlated ZMQ KV & Render Proof)
- **Artifact**: [`T04-precise-prefix-cache.json`](artifacts/test-results/audit-2026-10-22/T04-precise-prefix-cache.json)
- **Audit Corrections**:
  - Added per-request metric snapshots correlating each `request_id` (`t04-req-0` through `t04-req-5`) with:
    1. EPP's `/v1/completions/render` call delta (`+1.0` per request),
    2. ZMQ KV event reception (`+1.0` message per request on port `5556`),
    3. KV block index admissions (`+36.0` blocks on cold seed) and exact block lookup hits (`+17.0` blocks = `1,088` tokens on every warm request), and
    4. Actual vLLM `prefix_cache_hits_total` delta (`+1,088.0` tokens on `87nlp`).
- **Empirical Per-Request Trace**:

| Request ID | Phase | Selected Pod | Render Calls $\Delta$ | ZMQ Msgs $\Delta$ | KV Blocks Admitted $\Delta$ | KV Block Lookup Hits $\Delta$ | EPP Predicted Cached Tokens $\Delta$ | vLLM Actual Cache Hits $\Delta$ | Latency (s) |
|---|---|---|---|---|---|---|---|---|---|
| `t04-req-0` | `cold_seed` | `87nlp` | `+1.0` | `+1.0` | `+36.0` | `0.0` | `0.0` | `0.0` | `1.1220` |
| `t04-req-1` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | **`1,088.0`** | `1.0240` |
| `t04-req-2` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | **`1,088.0`** | `0.8993` |
| `t04-req-3` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | **`1,088.0`** | `0.8920` |
| `t04-req-4` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | **`1,088.0`** | `0.8751` |
| `t04-req-5` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | **`1,088.0`** | `0.9094` |

---

### `T05` — Load-Aware Routing & Concurrency Benchmark (3 Repetitions + Prompt Profiles)
- **Artifact**: [`T05-load-benchmark.json`](artifacts/test-results/audit-2026-10-22/T05-load-benchmark.json)
- **Audit Corrections**:
  - Previously, `T05` ran 1 trial per concurrency level and reduced `max_tokens` from `20` (`conc=1..8`) to `16` (`conc=16`).
  - Audited `T05` executes a dedicated warmup phase, maintains a **strictly constant `max_tokens=20` across all concurrency levels (`1, 2, 4, 8, 16`)**, runs **3 repetitions per level** (reporting mean and standard deviation), cross-checks client output tokens against vLLM Prometheus `generation_tokens_total`, and evaluates separate **Short Prompt (~35 tokens)** vs. **Long Prompt (~900 tokens)** profiles at concurrency `4`.
- **3-Repetition Concurrency Sweep (`max_tokens=20`, Warm Shared Prefix)**:

| Concurrency | Reps | Reqs / Rep | Error Rate | Output Throughput Mean ± SD (tok/s) | TTFT p50 Mean (s) | TTFT p95 Mean (s) | E2E Latency p95 Mean (s) | Prefix Cache Hit Rate |
|---|---|---|---|---|---|---|---|---|
| **`1`** | `3` | `4` | `0.0%` | **`17.93 ± 0.13`** | `0.6321` | `0.6413` | `1.1302` | `86.20%` |
| **`2`** | `3` | `4` | `0.0%` | **`33.68 ± 1.31`** | `0.6590` | `0.7098` | `1.2258` | `86.20%` |
| **`4`** | `3` | `4` | `0.0%` | **`67.35 ± 0.92`** | `0.6808` | `0.6813` | `1.1865` | `86.20%` |
| **`8`** | `3` | `8` | `0.0%` | **`122.53 ± 9.89`** | `0.7768` | `0.7782` | `1.3103` | `86.20%` |
| **`16`** | `3` | `16` | `0.0%` | **`224.65 ± 11.14`** | `0.8442` | `0.8466` | `1.4240` | `86.20%` |

- **Prompt-Length Profile Comparison (`Concurrency = 4`, Uncached Unique Prompts, `max_tokens=20`)**:
  - **Short Prompts (`~35` tokens)**: TTFT p50 = **`0.6552s`** (`0.6562s` p95), E2E p95 = `1.1604s`, Output Throughput = **`68.89 tok/s`**.
  - **Long Prompts (`~900` tokens)**: TTFT p50 = **`1.3075s`** (`1.5313s` p95), E2E p95 = `2.0209s`, Output Throughput = **`39.46 tok/s`** (`87nlp: 2.0`, `vc7ns: 2.0`).

---

### `T06` — Flow Control and Priority Bands (Audited A/B Comparison)
- **Artifact**: [`T06-flow-control.json`](artifacts/test-results/audit-2026-10-22/T06-flow-control.json)
- **Audit Corrections**:
  - Upgraded [`deploy/llm-d/objectives.yaml`](deploy/llm-d/objectives.yaml) from deprecated `v1alpha2` (`spec.poolRef`) to `llm-d.ai/v1` (`spec.poolRefs: [{name: llm-d-router}]`).
  - Added an explicit A/B comparison between **Condition A (Flow Control Disabled / Unprioritized)** and **Condition B (Flow Control Enabled with Priority Bands `100` vs. `-10`)** under an identical `16`-request mixed burst (`12` long batch requests + `4` short interactive requests).
- **Empirical A/B Comparison**:

| Metric | Condition A: Flow Control Disabled (`optimized-baseline`) | Condition B: Flow Control Enabled (`flow-control`) |
|---|---|---|
| **Interactive (`premium-traffic`, `pri 100`) Succeeded / Sent** | `4 / 4` (`0` HTTP `429`) | **`4 / 4` (`100%` protected, `0` HTTP `429`)** |
| **Batch (`best-effort-traffic`, `pri -10`) Succeeded / Sent** | `12 / 12` (`0` HTTP `429`) | **`10 / 12` (`2` shed with HTTP `429`)** |
| **Dropped Reason Header (`x-llm-d-request-dropped-reason`)** | None (`[]`) | **`["rejected-saturated"]`** |
| **Interactive TTFT p50 / p95 (s)** | `0.7490s` / `0.7642s` | **`3.3214s` / `3.3601s`** (`2.14x` faster than batch p95) |
| **Batch TTFT p50 / p95 (s)** | `0.8367s` / `0.9391s` | **`4.2660s` / `7.1840s`** |
| **EPP Priority `100` Dispatched $\Delta$** | `0.0` | **`+4.0`** |
| **EPP Priority `-10` Dispatched $\Delta$** | `0.0` | **`+12.0`** |
| **EPP `RejectedCapacity` $\Delta$** | `0.0` | **`+2.0`** |

---

### `T07` — Kubernetes Pod Scaling, Continuous-Traffic Rollout & Failure Recovery
- **Artifact**: [`T07-scaling-recovery.json`](artifacts/test-results/audit-2026-10-22/T07-scaling-recovery.json)
- **Audit Corrections**:
  - Added explicit `strategy: { type: RollingUpdate, rollingUpdate: { maxSurge: 1, maxUnavailable: 0 } }` to [`deploy/model-server/base/decode-deployment.yaml`](deploy/model-server/base/decode-deployment.yaml).
  - Sent **continuous background inference requests** during Step 4 (active Pod deletion) and Step 5 (rolling update) to measure in-transition availability.
  - Explicitly separated `pod_replica_scaling_status: "PASS"` from `cluster_node_autoscaling_status: "NOT_APPLICABLE"` (since all 1–3 replicas co-locate on the single `c3-standard-22` node).
- **Empirical Evidence**:
  - `1_scale_to_1_replica`: `1` Ready pod on `c3-standard-22`, `epp_ready_endpoints: 1.0`, TTFT `0.6182s`.
  - `2_scale_to_2_replicas`: `2` Ready pods on `c3-standard-22`, `epp_ready_endpoints: 2.0`, TTFT `0.6072s`.
  - `3_scale_out_to_3_replicas_same_node`: `3` Ready pods co-located on `c3-standard-22` (`18,000m / 21,875m` CPU), `epp_ready_endpoints: 3.0`, TTFT `0.6260s`.
  - `4_pod_deletion_under_continuous_traffic`: **`5 / 5` continuous requests succeeded (`100%` availability, `0.6249s` p50 TTFT)** while an active replica was deleted and replaced.
  - `5_rolling_update_under_continuous_traffic`: **`5 / 5` continuous requests succeeded (`100%` availability, `0.6056s` p50 TTFT)** during the rolling restart to ReplicaSet `648ffb78d4`.
  - `6_steady_state_2_replicas`: Restored `2` Ready pods (`flh2j`, `mjlnt`), `epp_ready_endpoints: 2.0`, TTFT `0.6046s`.

---

### `T08` — Prefill/Decode (P/D) Disaggregation CPU Feasibility
- **Artifact**: [`T08-pd-feasibility.json`](artifacts/test-results/audit-2026-10-22/T08-pd-feasibility.json)
- **Audit Corrections**:
  - Reclassified overall `status` from `PASS` to **`NOT_SUPPORTED`** (`execution_status: "PASS"`, `control_plane_pd_scheduling_status: "PASS"`, `data_plane_kv_transfer_status: "NOT_SUPPORTED"`).
  - Fixed [`deploy/model-server/overlays/experimental-small/pd-experiment/pd-probe-pod.yaml`](deploy/model-server/overlays/experimental-small/pd-experiment/pd-probe-pod.yaml) so `KVConnectorFactory.get_connector_class()` receives a `KVTransferConfig(kv_connector=cname, kv_role="kv_both")` instance rather than a raw string.
  - Verified on the live cluster that `llm-d-router-epp` loads [`deploy/llm-d/pd-disaggregation-values.yaml`](deploy/llm-d/pd-disaggregation-values.yaml) (`always-disagg-pd-decider`, `disagg-profile-handler`, `prefill-filter`, `decode-filter`) cleanly (`epp_pod_ready_with_pd_plugins: true`), while the vLLM CPU container lacks `nixl`, `ucx`, `mooncake`, and `lmcache`.

---

### `T09` — Infrastructure Consistency, Live GCP Ownership & CPU-Only Safety
- **Artifact**: [`T09-consistency-safety.json`](artifacts/test-results/audit-2026-10-22/T09-consistency-safety.json)
- **Empirical Evidence**:
  - `terraform fmt -check` & `terraform validate`: `true`.
  - `terraform plan -detailed-exitcode`: Exit code `0` (`24` managed resources in state, zero drift).
  - Live GCP inventory cross-check: `0` unmanaged forwarding rules/load balancers (`[]`), `1` cluster (`llm-d-cpu-lab`), `1` custom VPC (`llm-d-cpu-lab-vpc`), `1` Cloud Router (`llm-d-cpu-lab-router`), `2` GKE nodes (`c3-standard-22` + `e2-standard-4`).
  - `0` accelerator references in live Pod specs; `0` external `LoadBalancer`/`NodePort` Kubernetes Services.

---

### `T10` — Monitoring and Telemetry Correctness (Live Scrape & Cloud Monitoring API)
- **Artifact**: [`T10-monitoring-telemetry.json`](artifacts/test-results/audit-2026-10-22/T10-monitoring-telemetry.json)
- **Empirical Evidence**:
  - Sent `2` probe requests through `llm-d-router-epp`; verified `epp_request_total_delta == +2.0` and `vllm_request_success_total_delta == +2.0`.
  - Queried `https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/timeSeries` across all **12 dashboard metric types** defined in [`infra/terraform/monitoring.tf`](infra/terraform/monitoring.tf); **all 12/12 returned active time series** (e.g., `15` series for `vllm:time_to_first_token_seconds/histogram`, `11` for `llm_d_epp_request_total/counter`, `9` for `llm_d_epp_ready_endpoints/gauge`).
  - Documented that GKE `auto_monitoring_config { scope = "ALL" }` auto-created `PodMonitoring` `gke-ac-5fc7d6c55e435c9003a323e6629635e266383d4a2dd6ea79d8dd99bfd1cf114a` alongside `vllm-cpu-modelserver`.

---

### `T11` — 3-Way Cache Routing Ablation Study (Basic Service vs. Approx vs. Precise)
- **Artifact**: [`T11-cache-routing-ablation.json`](artifacts/test-results/audit-2026-10-22/T11-cache-routing-ablation.json)
- **Workload Design**:
  - `3` distinct `~600`-token system prefixes (`P0, P1, P2`), each repeated `4` rounds (`12` requests total per arm: `1` cold round + `3` warm rounds; theoretical max prefix hit rate $\approx 72.6\%$).
  - Because `3` prefixes and `2` replicas are coprime ($\gcd(3, 2) = 1$), cache-unaware L4 round-robin across Service endpoints sends Round 1 of every prefix to the **wrong** replica (`0%` hit rate in Round 1), incurring `6` cold prefill computations instead of `3`.
- **Empirical Comparison**:

| Strategy | Total Reqs | Prefix Queries $\Delta$ | Prefix Hits $\Delta$ | Overall Hit Rate | Warm TTFT p50 (s) | Warm TTFT p95 (s) | Wall Time (s) | Throughput (tok/s) | Replica Split (`flh2j` / `mjlnt`) |
|---|---|---|---|---|---|---|---|---|---|
| **1. Basic K8s Service (L4 Round-Robin)** | `12/12` | `7,932` | `3,840` | **`48.41%`** | `0.6975` | `1.0100` | `18.335` | `5.40` | `6 / 6` |
| **2. `llm-d` Approximate Prefix-Cache** | `12/12` | `7,932` | `5,760` | **`72.62%`** (`+50%` hits) | `0.6764` | **`0.6947`** (`-31%` p95) | **`15.734`** | **`8.33`** | `8 / 4` (`2` prefixes / `1` prefix) |
| **3. `llm-d` Precise Prefix-Cache (ZMQ+Render)** | `12/12` | `7,944` | `5,760` | **`72.51%`** (`+50%` hits) | **`0.6758`** | **`0.6831`** (`-32%` p95) | `16.453` | `6.69` | `4 / 8` (`1` prefix / `2` prefixes) |

- **Interpretation & Methodological Notes (`T02` vs. `T11`)**:
  - **Cache-Aware vs. Baseline Scope**: This 12-request study (where all 3 prefixes fit comfortably in vLLM's `4 GiB` RAM KV cache without block evictions) demonstrates that **both `llm-d` cache-aware strategies (Approximate and Precise) significantly outperform the cache-unaware baseline (`~72.6%` vs. `48.41%` hit rate)**. It does **not** establish general superiority of Precise over Approximate routing: in non-evicting workloads, both achieve identical cache hit counts (`5,760` tokens), and Approximate routing completes in slightly lower wall time (`15.734s` vs. `16.453s`) because it avoids per-request HTTP `/v1/completions/render` tokenization overhead. Precise routing's specific advantage applies when memory pressure causes **KV-cache block evictions** (tracked immediately via ZMQ `BlockRemoved` events).
  - **Why `T02` Showed `10 / 0` vs. `T11` Showing `6 / 6` on Basic K8s Service**: In `T02`, the test connected through a single `kubectl port-forward svc/experimental-small-vllm-vllm-basic-service 8000` tunnel; `kubectl port-forward svc/...` resolves the Service selector once on the client to a single Pod IP (and standard Kubernetes `kube-proxy` L4 load-balancing operates at TCP connection establishment rather than per HTTP request over reused connections), sending all 10 requests to one Pod (`10 / 0`). In `T11`, Arm 1 opened separate port-forward tunnels to each Ready Pod endpoint (`pod[0]` and `pod[1]`) and alternated requests (`req_idx % 2`) to emulate connection-level L4 round-robin (`6 / 6` split).

---

### `T12` — Overload, Queueing, Capacity Shedding & Post-Burst Recovery
- **Artifact**: [`T12-overload-queueing-recovery.json`](artifacts/test-results/audit-2026-10-22/T12-overload-queueing-recovery.json)
- **Empirical Evidence**:
  - Issued an `18`-request concurrent burst of `best-effort-traffic` (`priority: -10`, `max_tokens=32`) under `flow-control`:
    - **`10` requests succeeded (`HTTP 200`)** after queueing (`3.5042s` p50 TTFT, `6.3342s` p95 TTFT).
    - **`8` excess requests were deterministically shed with `HTTP 429`** (`0.7638s` p50 fast-fail latency).
    - **`0` unexpected `5xx` errors** and **`0` container restarts** (`restarts_before: 0`, `restarts_after: 0`).
  - **Post-Burst Recovery**: Sent `4` sequential probe requests immediately after the burst; **`4 / 4` succeeded** with steady-state TTFT returning to **`0.6194s`** and in-flight gauges drained to `0.0`.

---

### `T13` — Endpoint and Protocol Resilience
- **Artifact**: [`T13-endpoint-protocol-resilience.json`](artifacts/test-results/audit-2026-10-22/T13-endpoint-protocol-resilience.json)
- **Empirical Evidence**:
  - **Error Path Checks**: Unknown model (`non-existent-model-xyz`) -> HTTP `404`; malformed JSON (`{"model": "broken", `) -> HTTP `400`; negative `max_tokens: -5` -> HTTP `400`.
  - **Client Stream Cancellation**: Opened an SSE stream (`max_tokens=120`), read `3` chunks, and abruptly closed the TCP socket; verified `vllm:num_requests_running` returned to **`0.0`** on both pods (no leaked batch slots).
  - **Router Restart Recovery**: Executed `kubectl rollout restart deploy/llm-d-router-epp`; confirmed `llm_d_epp_ready_endpoints` recovered to **`2.0`** and post-restart inference succeeded with **`0.6171s` TTFT**.

---

### `T14` — Node Placement, CPU Capacity Math, Rolling Update at `maxReplicas: 3`, and Live Bounded HPA Verification
- **Artifacts**: [`gap-closure-2026-10-23/T14-placement-capacity-validation.json`](artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json) and [`audit-2026-10-22/T14-placement-capacity-validation.json`](artifacts/test-results/audit-2026-10-22/T14-placement-capacity-validation.json)
- **Empirical Evidence**:
  1. **Live Node CPU Accounting & Rolling Update Math at `maxReplicas: 3`**:
     - `c3-standard-22`: `22,000m` capacity, **`21,875m` allocatable**, `740m` non-vLLM DaemonSet requests, **`21,135m` available for vLLM**.
     - At `replicas: 2`: `12,740m` requested, **`9,135m` free** -> rolling update with `maxSurge: 1, maxUnavailable: 0` schedules the 3rd surge Pod cleanly (`18,740m <= 21,875m`, verified in `T07`).
     - At `replicas: 3` (`maxReplicas: 3`): `18,740m` requested, **`3,135m` free (`< 6,000m`)**. Triggering a rolling update at `replicas: 3` with `maxSurge: 1, maxUnavailable: 0` requires `24,740m` (`2,865m` shortfall) and was empirically verified to stall with the 4th surge Pod stuck in `Pending` (`0/2 nodes are available: 1 Insufficient cpu, 1 node(s) didn't match Pod's node affinity/selector`), before being cleanly undone via `kubectl rollout undo`.
  2. **Live Bounded HPA Verification (`2 -> 3 -> 2` Replicas)**:
     - [`hpa-optional.yaml`](deploy/model-server/overlays/experimental-small/hpa-optional.yaml) (`minReplicas: 2`, `maxReplicas: 3`, target CPU `75%`) is not installed by default so fixed-replica benchmarks remain deterministic.
     - During `T14`, applying `hpa-optional.yaml` and driving concurrent CPU inference load caused live CPU utilization to reach **`83%`–`94%` (`> 75%`)**, triggering **`SuccessfulRescale` (`2 -> 3` replicas)**; stopping the load caused CPU utilization to drop to **`1%`–`9%` (`< 75%`)**, triggering **`SuccessfulRescale` (`3 -> 2` replicas)**, after which the optional HPA was removed.
  3. **Startup Warmup vs. Decode JIT Delay**:
     - Verified that [`decode-deployment.yaml`](deploy/model-server/base/decode-deployment.yaml) `startupProbe` and `readinessProbe` check `GET /v1/models:8000` (which returns `200 OK` before vLLM CPU executes its ~90s first-decode Torch/OneDNN JIT compilation). Documented as an open production-readiness item (external client warmup is used in `benchmark_runner.py`).

---

### `T15` — Core Routing & Preflight Subset Reproducibility Verification (`T00`–`T04`)
- **Artifacts**: [`gap-closure-2026-10-23/T15-reproducibility.json`](artifacts/test-results/gap-closure-2026-10-23/T15-reproducibility.json) and [`audit-2026-10-22/T15-reproducibility.json`](artifacts/test-results/audit-2026-10-22/T15-reproducibility.json)
- **Scope & Empirical Evidence**:
  - `T15` re-executes the non-disruptive **core routing and preflight subset (`T00`–`T04`)** into a clean subdirectory without overwriting historical runs (`reproducibility_scope: "subset_T00_to_T04"`, `full_suite_reproduced_in_t15: false`).
  - All `5 / 5` subset scenarios (`T00`–`T04`) matched the audited `PASS` status across independent runs.

---

## 3. Individual Test Documentation Catalog (`docs/tests/`)

Each test has a dedicated, 14-section deep-dive document in **[`docs/tests/README.md`](docs/tests/README.md)**:
- [`T00-preflight.md`](docs/tests/T00-preflight.md) — Infrastructure & CPU-Only Preflight
- [`T01-model-serving.md`](docs/tests/T01-model-serving.md) — CPU Model Serving Smoke Test
- [`T02-epp-routing-and-failover.md`](docs/tests/T02-epp-routing-and-failover.md) — Two Replicas, EPP Routing & Failover Proof
- [`T03-approximate-prefix-cache-routing.md`](docs/tests/T03-approximate-prefix-cache-routing.md) — Approximate Prefix-Cache Routing
- [`T04-precise-prefix-cache-routing.md`](docs/tests/T04-precise-prefix-cache-routing.md) — Precise Prefix-Cache Routing (ZMQ + Render)
- [`T05-load-and-concurrency.md`](docs/tests/T05-load-and-concurrency.md) — Load-Aware Concurrency Benchmark
- [`T06-flow-control-ab.md`](docs/tests/T06-flow-control-ab.md) — Flow Control & Priority Bands A/B Test
- [`T07-scaling-and-recovery.md`](docs/tests/T07-scaling-and-recovery.md) — Pod Scaling, Continuous-Traffic Rollout & Recovery
- [`T08-pd-disaggregation-feasibility.md`](docs/tests/T08-pd-disaggregation-feasibility.md) — Prefill/Decode (P/D) CPU Feasibility Probe
- [`T09-infrastructure-consistency.md`](docs/tests/T09-infrastructure-consistency.md) — Terraform Zero-Drift & Live GCP Ownership Audit
- [`T10-monitoring-and-telemetry.md`](docs/tests/T10-monitoring-and-telemetry.md) — Monitoring & Cloud Monitoring TimeSeries
- [`T11-cache-routing-ablation.md`](docs/tests/T11-cache-routing-ablation.md) — 3-Way Cache Routing Ablation Study
- [`T12-overload-and-recovery.md`](docs/tests/T12-overload-and-recovery.md) — Overload, Queueing, Shedding & Recovery
- [`T13-endpoint-and-protocol-resilience.md`](docs/tests/T13-endpoint-and-protocol-resilience.md) — Endpoint & Protocol Resilience
- [`T14-placement-capacity-and-hpa.md`](docs/tests/T14-placement-capacity-and-hpa.md) — Node Placement, Capacity Math, `maxReplicas: 3` Rollout & Live HPA
- [`T15-subset-reproducibility.md`](docs/tests/T15-subset-reproducibility.md) — Non-Disruptive Subset Reproducibility (`T00`–`T04`)
