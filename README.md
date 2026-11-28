<div align="center">

# `llm-d` CPU-Only Distributed Inference Lab on GKE

**Stateful KV-Cache-Aware Routing, Outbound ZeroMQ Block Indexing & Priority-Band Flow Control with `llm-d` (`v1.0.0`) and `vLLM CPU` (`v0.31.0`) on Intel Sapphire Rapids AMX**

[![GKE Standard](https://img.shields.io/badge/GKE-100%25_CPU--Only-4285F4?logo=googlekubernetesengine&logoColor=white)](infra/terraform/)
[![llm-d](https://img.shields.io/badge/llm--d-v1.0.0-00ADD8?logo=kubernetes&logoColor=white)](https://github.com/llm-d/llm-d)
[![vLLM CPU](https://img.shields.io/badge/vLLM_CPU-v0.31.0%20%7C%20Intel%20AMX-7C3AED)](https://docs.vllm.ai/)
[![Terraform](https://img.shields.io/badge/Terraform-%3E%3D%201.5-844FBA?logo=terraform&logoColor=white)](infra/terraform/)
[![Audited Tests](https://img.shields.io/badge/Audited_Tests-T00--T15_Verified-16A34A)](EXPERIMENTS.md)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

[**Architecture**](#1-system-architecture--component-matrix) · [**Benchmarks**](#2-empirical-benchmark-highlights) · [**Test Matrix (`T00`–`T15`)**](#3-audited-verification-matrix-t00t15) · [**Quickstart**](#4-quickstart--end-to-end-reproduction) · [**13-Chapter Curriculum**](#5-documentation--learning-library)

</div>

---

A complete, reproducible, **100% CPU-only** distributed LLM inference architecture, benchmark suite, and 13-chapter engineering curriculum for [`llm-d`](https://github.com/llm-d/llm-d) (`v1.0.0`) on Google Kubernetes Engine (GKE). Provisioned with Terraform and running `vllm-openai-cpu:v0.31.0` (`Qwen/Qwen2.5-0.5B-Instruct` BF16) on 4th Gen Intel Xeon Scalable processors (**Sapphire Rapids AMX**), this lab demonstrates stateful KV-cache-aware routing, real-time ZeroMQ KV block indexing, priority-band flow control, and Kubernetes resilience with **zero GPUs or TPUs**.

---

## Key Highlights

- **100% CPU-Only Distributed Inference**: Runs `llm-d-router-standalone:v1.0.0` (`epp:v0.5.1` + `envoy:v1.37.0`) and `vllm-openai-cpu:v0.31.0` (`Qwen/Qwen2.5-0.5B-Instruct` BF16) across isolated GKE Standard CPU node pools (`e2-standard-4` control plane + `c3-standard-22` Intel AMX inference plane).
- **Four Composable `llm-d` Router Modes**:
  1. **`optimized-baseline`** — Approximate prefix-cache affinity + CPU-calibrated token load scoring (`512`-token saturation threshold).
  2. **`precise-prefix-cache`** — Outbound ZeroMQ `KVEvents` (`BlockStored` / `BlockRemoved` on `:5556`) + HTTP `/v1/completions/render` tokenization for exact PagedAttention block-hash routing.
  3. **`flow-control`** — Priority-band request queueing (`InferenceObjective` `v1`) and deterministic `HTTP 429` (`rejected-saturated`) load shedding under overload.
  4. **`pd-disaggregation`** — Control-plane prefill/decode profile scheduling validation and data-plane CPU KV connector feasibility probe (`T08`).
- **16 Audited Verification & Benchmark Scenarios (`T00`–`T15`)**: Zero-dependency Python benchmark runner ([`scripts/benchmark_runner.py`](scripts/benchmark_runner.py)), preserved JSON evidence ([`artifacts/test-results/`](artifacts/test-results/)), and 14-section deep-dive guides for every scenario ([`docs/tests/`](docs/tests/README.md)).
- **13-Chapter Distributed Inference Curriculum**: Textbook-grade learning path ([`docs/learning/`](docs/learning/README.md)) covering Envoy `ext_proc`, GAIE CRDs, vLLM CPU AMX/NUMA tuning, PagedAttention prefix caching, ZeroMQ pub/sub telemetry, overload control, Cloud Monitoring, and Kubernetes CPU scheduling math.

---

## 1. System Architecture & Component Matrix

```mermaid
flowchart LR
  Client["Client / Benchmark Suite<br/>(OpenAI API HTTP)"] -->|"Port-Forward / ClusterIP :80"| Envoy["llm-d-router-epp Pod<br/>(envoy-proxy container :8081)"]
  Envoy <-->|"gRPC ext_proc (:9002 localhost)"| EPP["llm-d-router-epp Pod<br/>(epp container :9002/:9090)<br/>- Prefix-Cache Affinity Filter<br/>- Precise KV Block Index (ZMQ)<br/>- Token Load Scorer (CPU-calibrated)<br/>- Flow Control & Priority Bands"]
  Envoy -->|"Direct Pod IP (:8000)"| Pod1["vLLM CPU Replica 1<br/>(experimental-small-vllm-decode)<br/>c3-standard-22 Intel AMX"]
  Envoy -->|"Direct Pod IP (:8000)"| Pod2["vLLM CPU Replica 2<br/>(experimental-small-vllm-decode)<br/>c3-standard-22 Intel AMX"]
  EPP -.->|"POST /v1/completions/render (:8000)"| Pod1
  EPP -.->|"POST /v1/completions/render (:8000)"| Pod2
  EPP -.->|"Outbound ZMQ SUB/DEALER (:5556/:5559)"| Pod1
  EPP -.->|"Outbound ZMQ SUB/DEALER (:5556/:5559)"| Pod2
```

| Layer | Component | Pinned Version / Artifact | Role in Lab |
| :--- | :--- | :--- | :--- |
| **Infrastructure** | GKE Standard Cluster | `1.36` (`REGULAR` channel) | `system-pool` (`e2-standard-4`) + `cpu-inference-pool` (`c3-standard-22` Intel Sapphire Rapids AMX, `0` GPUs/TPUs) |
| **Control Plane** | Gateway API Inference Extension | `v1.0.0` (`inference.networking.k8s.io/v1` + `llm-d.ai/v1`) | `InferencePool` (`llm-d-router`) and `InferenceObjective` (`premium-traffic`, `best-effort-traffic`) CRDs |
| **Data-Plane Proxy** | Envoy Proxy Sidecar | `docker.io/envoyproxy/envoy:v1.37.0` | Terminates client HTTP `:8081`, invokes EPP over gRPC `ext_proc`, forwards directly to selected vLLM Pod IP `:8000` |
| **Endpoint Picker** | `llm-d` EPP Scheduler | `ghcr.io/llm-d/llm-d-inference-scheduler:v0.5.1` | Evaluates prefix-cache affinity, ZMQ KV block index, in-flight token saturation, and priority bands |
| **Model Server** | vLLM CPU Engine | `docker.io/vllm/vllm-openai-cpu:v0.31.0` | Serves `Qwen/Qwen2.5-0.5B-Instruct` (`bfloat16`, `--block-size 64`, `VLLM_CPU_KVCACHE_SPACE=4`, OpenMP `6` threads) |
| **Observability** | Google Cloud Managed Prometheus | `monitoring.googleapis.com/v1` | Scrapes EPP (`:9090`) and vLLM (`:8000`) into a 12-widget Cloud Monitoring Dashboard |

See **[`ARCHITECTURE.md`](ARCHITECTURE.md)** for end-to-end control-plane, data-plane, ZMQ KV indexing, flow-control, and P/D disaggregation sequence diagrams, and **[`FEASIBILITY.md`](FEASIBILITY.md)** for the `official-cpu` vs. `experimental-small` hardware sizing analysis.

---

## 2. Empirical Benchmark Highlights

### A. 3-Way Prefix-Cache Routing Ablation (`T11`: 3 Shared Prefixes $\times$ 4 Rounds Across 2 Replicas)

Because `3` distinct `~600`-token system prefixes and `2` vLLM replicas are coprime ($\gcd(3, 2) = 1$), cache-unaware L4 round-robin routes the second round of every prefix to the wrong replica (`0%` hit rate in Round 1). Both `llm-d` cache-aware strategies pin each prefix to the replica holding its warm KV blocks, achieving the theoretical maximum **`~72.6%` overall hit rate** (**`97.62%` warm-only hit rate** in `T03`) and cutting warm `p95` TTFT by **`31%–32%`**:

| Routing Strategy | Prefix Queries $\Delta$ | Prefix Hits $\Delta$ | Overall Hit Rate | Warm TTFT p50 | Warm TTFT p95 | Wall Time | Replica Split |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **1. Basic K8s Service (L4 Round-Robin)** | `7,932` | `3,840` | `48.41%` | `0.6975s` | `1.0100s` | `18.33s` | `6 / 6` |
| **2. `llm-d` Approximate Prefix-Cache** | `7,932` | **`5,760`** | **`72.62%` (`+50%`)** | `0.6764s` | **`0.6947s` (`-31%`)** | **`15.73s`** | `8 / 4` (`2` / `1` prefix) |
| **3. `llm-d` Precise KV Index (ZMQ + Render)** | `7,944` | **`5,760`** | **`72.51%` (`+50%`)** | **`0.6758s`** | **`0.6831s` (`-32%`)** | `16.45s` | `4 / 8` (`1` / `2` prefix) |

### B. Multi-Replica CPU Concurrency Scaling (`T05`: 3 Repetitions per Level, `max_tokens=20`)

| Concurrency | Repetitions | Error Rate | Output Throughput (Mean ± SD) | TTFT p50 Mean | TTFT p95 Mean | E2E Latency p95 Mean |
| :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **`1`** | `3` | `0.0%` | **`17.93 ± 0.13 tok/s`** | `0.6321s` | `0.6413s` | `1.1302s` |
| **`2`** | `3` | `0.0%` | **`33.68 ± 1.31 tok/s`** | `0.6590s` | `0.7098s` | `1.2258s` |
| **`4`** | `3` | `0.0%` | **`67.35 ± 0.92 tok/s`** | `0.6808s` | `0.6813s` | `1.1865s` |
| **`8`** | `3` | `0.0%` | **`122.53 ± 9.89 tok/s`** | `0.7768s` | `0.7782s` | `1.3103s` |
| **`16`** | `3` | `0.0%` | **`224.65 ± 11.14 tok/s`** | `0.8442s` | `0.8466s` | `1.4240s` |

### C. Priority-Band Flow Control & Overload Shedding (`T06` & `T12`)

Under a `16`-request mixed saturation burst (`12` long batch requests at `priority: -10` + `4` interactive requests at `priority: 100`), `llm-d` Flow Control protects **`100%` (`4/4`) of `premium-traffic`** with **`2.14x` lower p95 TTFT** (`3.36s` vs. `7.18s`) while shedding excess `best-effort-traffic` with fast-fail **`HTTP 429` (`x-llm-d-request-dropped-reason: rejected-saturated`)**.

---

## 3. Audited Verification Matrix (`T00`–`T15`)

All sixteen scenarios were executed and audited against the live GKE cluster. Full raw outputs are preserved in [`artifacts/test-results/audit-2026-10-22/`](artifacts/test-results/audit-2026-10-22/summary.json), [`artifacts/test-results/repro-2026-10-22/`](artifacts/test-results/repro-2026-10-22/summary.json), and [`artifacts/test-results/gap-closure-2026-10-23/`](artifacts/test-results/gap-closure-2026-10-23/summary.json):

| ID | Test Guide | Audited Status | Exec / Capability | Primary Artifact | Empirical Summary |
| :--- | :--- | :---: | :---: | :--- | :--- |
| **`T00`** | [Infrastructure & CPU-Only Preflight](docs/tests/T00-preflight.md) | **`PASS`** | `PASS` / `PASS` | [`T00-preflight.json`](artifacts/test-results/audit-2026-10-22/T00-preflight.json) | `2` CPU nodes (`c3-standard-22` + `e2-standard-4`), `0` GPUs/TPUs in cluster or manifests |
| **`T01`** | [CPU Model Serving Smoke Test](docs/tests/T01-model-serving.md) | **`PASS`** | `PASS` / `PASS` | [`T01-smoke-test.json`](artifacts/test-results/audit-2026-10-22/T01-smoke-test.json) | `0.6196s` TTFT, `24.6ms` ITL, **`40.48 tok/s`** single-stream decode; `404`/`400` negative checks |
| **`T02`** | [Two Replicas, EPP Routing & Failover](docs/tests/T02-epp-routing-and-failover.md) | **`PASS`** | `PASS` / `PASS` | [`T02-epp-routing.json`](artifacts/test-results/audit-2026-10-22/T02-epp-routing.json) | `10/10` `ext_proc` headers (`6/4` split); label-removal failover proved `0.0` reqs on removed pod |
| **`T03`** | [Approximate Prefix-Cache Routing](docs/tests/T03-approximate-prefix-cache-routing.md) | **`PASS`** | `PASS` / `PASS` | [`T03-prefix-cache-routing.json`](artifacts/test-results/audit-2026-10-22/T03-prefix-cache-routing.json) | Cold `0%` (`0.796s` TTFT) -> **Warm-only `97.62%` hit rate** (`0.623s` TTFT, `1.28x` speedup) |
| **`T04`** | [Precise Prefix-Cache Routing (ZMQ)](docs/tests/T04-precise-prefix-cache-routing.md) | **`PASS`** | `PASS` / `PASS` | [`T04-precise-prefix-cache.json`](artifacts/test-results/audit-2026-10-22/T04-precise-prefix-cache.json) | Per-request trace: `+1` `/v1/*/render` call, `+17` ZMQ KV block hits (`1,088` predicted == `1,088` actual) |
| **`T05`** | [Load-Aware Concurrency Benchmark](docs/tests/T05-load-and-concurrency.md) | **`PASS`** | `PASS` / `PASS` | [`T05-load-benchmark.json`](artifacts/test-results/audit-2026-10-22/T05-load-benchmark.json) | 3 reps per level (`c=1..16`): **`17.93 ± 0.13` -> `224.65 ± 11.14 tok/s`**, `0%` errors |
| **`T06`** | [Flow Control & Priority Bands A/B](docs/tests/T06-flow-control-ab.md) | **`PASS`** | `PASS` / `PASS` | [`T06-flow-control.json`](artifacts/test-results/audit-2026-10-22/T06-flow-control.json) | `premium` (`pri 100`) `4/4` `200 OK` (`3.32s` TTFT) vs `best-effort` (`pri -10`) `7.18s` p95 & `2` shed (`429`) |
| **`T07`** | [Pod Scaling, Rollout & Recovery](docs/tests/T07-scaling-and-recovery.md) | **`PASS`** | `PASS` / `PASS` | [`T07-scaling-recovery.json`](artifacts/test-results/audit-2026-10-22/T07-scaling-recovery.json) | Scaled `1 -> 2 -> 3` on `c3-standard-22`; **`100%` availability (`5/5`)** during pod deletion & rolling update |
| **`T08`** | [P/D Disaggregation CPU Feasibility](docs/tests/T08-pd-disaggregation-feasibility.md) | **`NOT_SUPPORTED`** | `PASS` / `NOT_SUPPORTED` | [`T08-pd-feasibility.json`](artifacts/test-results/audit-2026-10-22/T08-pd-feasibility.json) | EPP P/D control plane loads (`PASS`); `vllm-openai-cpu:v0.31.0` lacks `nixl`/`ucx` KV transport (`NOT_SUPPORTED`) |
| **`T09`** | [Terraform & Live GCP Consistency](docs/tests/T09-infrastructure-consistency.md) | **`PASS`** | `PASS` / `PASS` | [`T09-consistency-safety.json`](artifacts/test-results/audit-2026-10-22/T09-consistency-safety.json) | `terraform plan` exit `0` (`24` resources), `0` unmanaged LBs/VPCs, `ClusterIP` Services only |
| **`T10`** | [Monitoring & Telemetry Verification](docs/tests/T10-monitoring-and-telemetry.md) | **`PASS`** | `PASS` / `PASS` | [`T10-monitoring-telemetry.json`](artifacts/test-results/audit-2026-10-22/T10-monitoring-telemetry.json) | Exact `+2.0` probe counter delta in EPP & vLLM; **12/12** Cloud Monitoring metric types active |
| **`T11`** | [3-Way Cache Routing Ablation](docs/tests/T11-cache-routing-ablation.md) | **`PASS`** | `PASS` / `PASS` | [`T11-cache-routing-ablation.json`](artifacts/test-results/audit-2026-10-22/T11-cache-routing-ablation.json) | Basic L4 RR (`48.41%` hits, `1.01s` p95) vs Approx (`72.62%`, `0.695s`) vs Precise (`72.51%`, `0.683s`) |
| **`T12`** | [Overload, Shedding & Recovery](docs/tests/T12-overload-and-recovery.md) | **`PASS`** | `PASS` / `PASS` | [`T12-overload-queueing-recovery.json`](artifacts/test-results/audit-2026-10-22/T12-overload-queueing-recovery.json) | 18-req burst: `10` `200 OK` + `8` fast-fail `429` (`0.76s`), `0` restarts; post-burst TTFT `0.619s` |
| **`T13`** | [Endpoint & Protocol Resilience](docs/tests/T13-endpoint-and-protocol-resilience.md) | **`PASS`** | `PASS` / `PASS` | [`T13-endpoint-protocol-resilience.json`](artifacts/test-results/audit-2026-10-22/T13-endpoint-protocol-resilience.json) | `404`/`400` negative tests, stream abort slot release (`running=0.0`), EPP restart recovery (`0.617s`) |
| **`T14`** | [Placement, Capacity Math & Live HPA](docs/tests/T14-placement-capacity-and-hpa.md) | **`PASS`** | `PASS` / `PASS` | [`T14-placement-capacity-validation.json`](artifacts/test-results/gap-closure-2026-10-23/T14-placement-capacity-validation.json) | Live HPA `2 -> 3 -> 2` verified (`94%` -> `9%` CPU); `replicas: 3` + `maxSurge: 1` shortfall (`24,740m > 21,875m`) |
| **`T15`** | [Subset Reproducibility (`T00`–`T04`)](docs/tests/T15-subset-reproducibility.md) | **`PASS`** | `PASS` / `PASS` | [`T15-reproducibility.json`](artifacts/test-results/gap-closure-2026-10-23/T15-reproducibility.json) | Clean-directory re-execution of `T00`–`T04` (`5/5` matched `PASS`) |

See **[`EXPERIMENTS.md`](EXPERIMENTS.md)** for complete methodology and analysis across all `16` scenarios.

---

## 4. Quickstart & End-to-End Reproduction

### 4.1 Prerequisites
- `gcloud`, `terraform` (`>= 1.5`), `kubectl`, `helm` (`>= 3.14`), `python3` (`>= 3.10`), `jq`, `curl`
- An authenticated Google Cloud project with `container.googleapis.com`, `compute.googleapis.com`, `iam.googleapis.com`, and `monitoring.googleapis.com` enabled:

```bash
export PROJECT_ID="your-gcp-project-id"
gcloud config set project "${PROJECT_ID}"
cp infra/terraform/terraform.tfvars.example infra/terraform/terraform.tfvars
# Edit infra/terraform/terraform.tfvars and set project_id = "your-gcp-project-id"
```

### 4.2 Provision the CPU-Only GKE Cluster
```bash
./scripts/deploy-infra.sh
./scripts/configure-kubectl.sh
```

### 4.3 Run Preflight & Deploy the `llm-d` Stack
```bash
# Verify 0 GPUs/TPUs and node pool readiness (T00):
./scripts/preflight.sh

# Deploy GAIE CRDs, llm-d-router-standalone (v1.0.0), and 2 vLLM CPU replicas:
REPLICAS=2 ROUTER_MODE=optimized-baseline ./scripts/deploy-llm-d.sh
```

### 4.4 Run Smoke Tests & the Audited Benchmark Suite (`T00`–`T15`)
```bash
# Run T01 steady-state smoke test:
./scripts/run-smoke-tests.sh

# Run the full T00-T15 verification & benchmark suite into a timestamped directory:
./scripts/run-all-tests.sh

# Inspect live cluster & two-dimensional test status matrix:
./scripts/report-status.sh
```

### 4.5 Switch `llm-d` Router Modes Dynamically
```bash
# Mode 1: Approximate Prefix-Cache + CPU Load Scoring (default)
ROUTER_MODE=optimized-baseline ./scripts/deploy-llm-d.sh

# Mode 2: Precise KV-Cache Index via Outbound ZMQ (:5556) + /v1/completions/render
ROUTER_MODE=precise-prefix-cache ./scripts/deploy-llm-d.sh

# Mode 3: Flow Control, Saturation Detection & Priority Bands (InferenceObjective v1)
ROUTER_MODE=flow-control ./scripts/deploy-llm-d.sh

# Mode 4: Prefill/Decode (P/D) Disaggregation Control-Plane Plugins
ROUTER_MODE=pd-disaggregation ./scripts/deploy-llm-d.sh
```

### 4.6 Clean Teardown
```bash
# Preview teardown plan (non-destructive dry run):
./scripts/teardown.sh --dry-run

# Destroy all Kubernetes workloads and Terraform-managed GCP infrastructure:
./scripts/teardown.sh --confirm
```

---

## 5. Documentation & Learning Library

### A. Core Architecture & Operations Guides
- **[`ARCHITECTURE.md`](ARCHITECTURE.md)** — Control-plane/data-plane topology, Envoy `ext_proc` lifecycle, ZMQ KV indexing, and flow-control architecture.
- **[`FEASIBILITY.md`](FEASIBILITY.md)** — Hardware adaptation matrix (`official-cpu` vs. `experimental-small`), vLLM CPU constraints, and capability support classification.
- **[`EXPERIMENTS.md`](EXPERIMENTS.md)** — Complete experimental methodology, per-request traces, and benchmark tables for `T00`–`T15`.
- **[`OPERATIONS.md`](OPERATIONS.md)** — Day-2 operational runbook, mode switching, scaling, diagnostics collection, and teardown procedures.

### B. 13-Chapter Distributed Inference Curriculum ([`docs/learning/README.md`](docs/learning/README.md))
1. [`01-llm-d-fundamentals.md`](docs/learning/01-llm-d-fundamentals.md) — `llm-d` Fundamentals & Why Standard Load Balancing Fails for LLMs
2. [`02-platform-architecture.md`](docs/learning/02-platform-architecture.md) — GCP, GKE, & Two-Pool CPU Topology (`e2-standard-4` + `c3-standard-22`)
3. [`03-request-lifecycle.md`](docs/learning/03-request-lifecycle.md) — End-to-End Request Lifecycle Across Envoy, `ext_proc`, EPP, and vLLM
4. [`04-router-envoy-epp.md`](docs/learning/04-router-envoy-epp.md) — Inside the Router Pod: Envoy Sidecar, `ext_proc`, and Endpoint Picker
5. [`05-inference-pools-objectives-and-routing.md`](docs/learning/05-inference-pools-objectives-and-routing.md) — `InferencePool`, `InferenceObjective`, and EPP Scoring Pipeline
6. [`06-vllm-cpu-inference.md`](docs/learning/06-vllm-cpu-inference.md) — CPU-Only LLM Inference with vLLM on Intel Sapphire Rapids AMX
7. [`07-kv-cache-and-prefix-caching.md`](docs/learning/07-kv-cache-and-prefix-caching.md) — PagedAttention KV Cache & Approximate Prefix-Cache Routing
8. [`08-zmq-kv-events-and-precise-routing.md`](docs/learning/08-zmq-kv-events-and-precise-routing.md) — ZeroMQ KV-Cache Events, `/v1/*/render`, & Precise Prefix-Cache Routing
9. [`09-flow-control-and-overload.md`](docs/learning/09-flow-control-and-overload.md) — Saturation Detection, Priority Bands, Queueing, & Load Shedding (`HTTP 429`)
10. [`10-observability-and-cloud-monitoring.md`](docs/learning/10-observability-and-cloud-monitoring.md) — Prometheus Metrics, `PodMonitoring`, & Cloud Monitoring Dashboards
11. [`11-scaling-scheduling-and-rollouts.md`](docs/learning/11-scaling-scheduling-and-rollouts.md) — CPU Scheduling Math, `maxSurge` Constraints, Pod Scaling, & Live HPA
12. [`12-cpu-prefill-decode-disaggregation.md`](docs/learning/12-cpu-prefill-decode-disaggregation.md) — Prefill/Decode (P/D) Disaggregation on CPU: Feasibility & Limits
13. [`13-security-cost-and-operations.md`](docs/learning/13-security-cost-and-operations.md) — Security Hardening, Capacity Guardrails, & Lifecycle Operations

### C. Engineering Reference ([`docs/reference/`](docs/reference/))
- [`docs/reference/architecture-decisions.md`](docs/reference/architecture-decisions.md) — Architecture Decision Records (`ADR-01` through `ADR-09`)
- [`docs/reference/glossary.md`](docs/reference/glossary.md) — Technical Glossary (`llm-d`, `GAIE`, `ext_proc`, `AMX`, `PagedAttention`, `KVEvents`, `NIXL`)
- [`docs/reference/troubleshooting.md`](docs/reference/troubleshooting.md) — Concrete Troubleshooting Guide & Failure Modes

---

## License

Licensed under the [MIT License](LICENSE).
