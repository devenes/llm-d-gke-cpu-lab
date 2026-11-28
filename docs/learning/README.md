# `llm-d` CPU-Only GKE Lab: Technical Learning Guide

Welcome to the comprehensive educational guide for the **`llm-d` CPU-Only Distributed Inference Lab on Google Kubernetes Engine (GKE)**.

This learning collection transforms the working infrastructure, Kubernetes manifests, routing configurations, and sixteen audited verification scenarios (`T00`–`T15`) in this repository into a step-by-step engineering curriculum. It is written for platform engineers, Kubernetes administrators, Google Cloud architects, and AI infrastructure engineers who want to understand **how distributed LLM inference works under the hood**—and why it requires fundamentally different routing, caching, flow-control, and capacity management primitives than traditional stateless microservices.

---

## 1. Epistemic Classification Standard Used Across This Guide

Every architectural claim and benchmark figure in this documentation is grounded in the repository's source files and preserved JSON test evidence. Throughout all chapters, capabilities are explicitly classified into six categories:

| Classification | Meaning | Example in This Lab |
|---|---|---|
| **Verified Implementation** | Code, Terraform resource, or Kubernetes manifest exists in this repository and was applied to the live cluster. | [`infra/terraform/`](../../infra/terraform/main.tf), [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml), [`deploy/model-server/overlays/experimental-small/`](../../deploy/model-server/overlays/experimental-small/kustomization.yaml) |
| **Empirically Tested Behavior** | Verified by executing live workload probes and recording quantitative evidence in [`artifacts/test-results/`](../../artifacts/test-results/audit-2026-10-22/summary.json). | Approximate (`T03`) and Precise (`T04`) prefix-cache routing, 3-way ablation (`T11`), Flow Control A/B (`T06`), Live HPA `2 -> 3 -> 2` (`T14`) |
| **Configuration Present, Not Enabled by Default** | Manifest or overlay exists in the repository for optional experimentation or alternate sizing, but is disabled in default steady state. | [`hpa-optional.yaml`](../../deploy/model-server/overlays/experimental-small/hpa-optional.yaml) (tested live in `T14`, removed afterward), [`deploy/gateway/optional/`](../../deploy/gateway/optional/gateway.yaml) |
| **Unverified in Live Run** | Configuration exists in the repository, but live execution was not performed (e.g., due to regional quota limits or bounded test scope). | [`official-cpu` overlay](../../deploy/model-server/overlays/official-cpu/kustomization.yaml) (`2-3x c3-highcpu-88`, blocked by regional `us-west4` `C3_CPUS = 50.0` limit) |
| **Unsupported Capability (`NOT_SUPPORTED`)** | Investigated empirically and proven unsupported by the current software/hardware stack. | CPU Prefill/Decode (P/D) data-plane KV tensor transfer in `vllm-openai-cpu:v0.31.0` ([`T08`](../tests/T08-pd-disaggregation-feasibility.md)) |
| **Future Production Recommendation** | Engineering improvement identified during auditing that is **not** implemented in the live manifests to preserve historical test reproducibility. | Replacing `httpGet /v1/models` `startupProbe` with an `exec` `/v1/chat/completions` decode-JIT warmup probe (see [Chapter 06](./06-vllm-cpu-inference.md) and [Chapter 11](./11-scaling-scheduling-and-rollouts.md)) |

---

## 2. Guided Learning Path (13 Chapters)

Read the chapters in order for a complete foundation, or jump directly to the topic of interest:

### Part I: Foundations & Architecture
1. [**Chapter 01 — `llm-d` Fundamentals & Distributed Inference Concepts**](./01-llm-d-fundamentals.md)
   - What `llm-d` is, why LLM inference is stateful and compute-asymmetric (Prefill vs. Decode), core latency/throughput metrics (TTFT, ITL, TPOT, tok/s), KV caching, and where standard Kubernetes load balancing falls short.
2. [**Chapter 02 — Platform Architecture on Google Kubernetes Engine**](./02-platform-architecture.md)
   - End-to-end GCP and GKE Standard topology (`us-west4-a`), two-pool node separation (`system-pool` on `e2-standard-4` vs. `cpu-inference-pool` on `c3-standard-22`), VPC-native networking, Workload Identity, Managed Prometheus, and Mermaid topology diagrams.
3. [**Chapter 03 — End-to-End Request Lifecycle**](./03-request-lifecycle.md)
   - Step-by-step walkthrough of an OpenAI `/v1/chat/completions` request through `Service/llm-d-router-epp`, Envoy's `ext_proc` filter, Endpoint Picker (EPP) scoring, direct Pod-IP routing, vLLM prefill/decode execution, SSE token streaming, and Prometheus counter updates.

### Part II: Intelligent Routing & Model Serving
4. [**Chapter 04 — Standalone Router: Envoy Proxy & Endpoint Picker (EPP)**](./04-router-envoy-epp.md)
   - Inside the two-container `llm-d-router-epp` Pod, gRPC `ext_proc` protocol mechanics, headless service endpoint discovery, label-based readiness and failover (`T02`), and why `kubectl port-forward svc/...` behaves differently from L7 routing.
5. [**Chapter 05 — `InferencePool`, `InferenceObjective`, and CPU Routing Calibration**](./05-inference-pools-objectives-and-routing.md)
   - Gateway API Inference Extension (`InferencePool` `v1`) and `llm-d` (`InferenceObjective` `v1` with `spec.poolRefs`), request priority bands (`100`, `0`, `-10`), and why calibrating `peakPrefillThroughput: 350` is critical on CPU vs. H100 GPUs (`15,928`).
6. [**Chapter 06 — vLLM CPU Inference on Intel Sapphire Rapids (AMX)**](./06-vllm-cpu-inference.md)
   - How `vllm-openai-cpu:v0.31.0` serves `Qwen/Qwen2.5-0.5B-Instruct` in `bfloat16` using Intel AMX (`amx_bf16`), OpenMP thread binding, memory reservation (`VLLM_CPU_KVCACHE_SPACE=4`), steady-state performance (`T01`, `T05`), and the ~90-second first-request Torch/OneDNN decode JIT compilation delay.

### Part III: Prefix Caching & Real-Time KV Indexing
7. [**Chapter 07 — KV Cache Mechanics & Prefix-Cache-Aware Routing**](./07-kv-cache-and-prefix-caching.md)
   - Why KV cache locality dominates TTFT on CPU, 64-token block hashing, cold vs. warm requests, cache affinity vs. L4 round-robin, and detailed analysis of our `T03`, `T04`, and `T11` 3-way ablation results.
8. [**Chapter 08 — ZMQ KV Events, `/v1/*/render`, and Precise Prefix-Cache Routing**](./08-zmq-kv-events-and-precise-routing.md)
   - Deep dive into `--enable-scale-out`, model-server tokenization via `/v1/completions/render`, ZMQ `PUB`/`ROUTER` KV-event streams (`ports 5556/5559`), `xxh64` block indexing in EPP, and request-level correlation from `T04`.

### Part IV: Reliability, Observability, Scaling & Disaggregation
9. [**Chapter 09 — Traffic Flow Control, Priority Bands, and Overload Shedding**](./09-flow-control-and-overload.md)
   - Saturation detection (`concurrency-detector`), priority-band queueing, deterministic HTTP `429` shedding (`rejected-saturated`), protecting interactive traffic under batch floods (`T06`), and post-burst recovery (`T12`).
10. [**Chapter 10 — Observability, Prometheus Scraping, and Cloud Monitoring**](./10-observability-and-cloud-monitoring.md)
    - vLLM and EPP metric catalogs, authenticated scraping on `:9090/metrics`, Google Cloud Managed Service for Prometheus (GMP), Cloud Monitoring dashboard verification (`T10`), and why duplicate `PodMonitoring` resources appeared.
11. [**Chapter 11 — Scaling, CPU Scheduling Math, HPA, and Rolling Updates**](./11-scaling-scheduling-and-rollouts.md)
    - Exact millicore accounting on `c3-standard-22` (`21,875m` allocatable), manual scaling and zero-downtime pod deletion (`T07`), live HPA `2 -> 3 -> 2` rescaling (`T14`), and why rolling updates with `maxSurge: 1, maxUnavailable: 0` succeed at `replicas: 2` but stall at `replicas: 3`.
12. [**Chapter 12 — Prefill/Decode (P/D) Disaggregation on CPU: Feasibility & Limits**](./12-cpu-prefill-decode-disaggregation.md)
    - Why P/D disaggregation exists, how the EPP P/D control plane works on CPU (`PASS`), and why the vLLM CPU data plane is classified `NOT_SUPPORTED` (`T08`) due to missing `nixl`/`ucx`/`mooncake`/`lmcache` transport backends.
13. [**Chapter 13 — Security, Sizing Profiles, and Lifecycle Operations**](./13-security-cost-and-operations.md)
    - Least-privilege IAM, Workload Identity, VPC/Cloud NAT architecture, Intel Xeon AMX machine family trade-offs, declarative sizing profiles (`experimental-small` vs. `official-cpu`), and verified teardown procedures.

---

## 3. Related Documentation Collections

- [**Individual Test Catalog (`docs/tests/README.md`)**](../tests/README.md): Detailed per-test documentation for all 16 scenarios (`T00`–`T15`), including hypotheses, runner internals, observed metrics, caveats, and exact JSON artifact paths.
- [**Reference Documentation (`docs/reference/`)**](../reference/glossary.md):
  - [**Technical Glossary (`docs/reference/glossary.md`)**](../reference/glossary.md)
  - [**Troubleshooting Guide (`docs/reference/troubleshooting.md`)**](../reference/troubleshooting.md)
  - [**Architecture Decisions (`docs/reference/architecture-decisions.md`)**](../reference/architecture-decisions.md)
