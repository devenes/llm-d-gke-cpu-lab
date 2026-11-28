# Architecture Decision Records (ADRs): `llm-d-gke-cpu-lab`

This document records the key architectural decisions made during the design, implementation, and engineering audit of the `llm-d-gke-cpu-lab` project, including the context, alternatives considered, decision taken, and empirical consequences.

---

## ADR-01: CPU-Only GKE Compute Architecture (`c3-standard-22` Intel Sapphire Rapids)

- **Status**: Accepted & Verified ([`T00`](../tests/T00-preflight.md), [`T09`](../tests/T09-infrastructure-consistency.md), [`T14`](../tests/T14-placement-capacity-and-hpa.md))
- **Context**: The project demonstrates the complete Kubernetes-native `llm-d` (`v1.0.0`) distributed inference control plane (Standalone Envoy + EPP `ext_proc`, load-aware/approximate/precise prefix-cache routing, priority-band flow control, autoscaling, and telemetry) under a strict **zero-GPU / zero-TPU** constraint.
- **Alternatives Considered**:
  1. *Standard E2/N2 VMs (`n2-standard-*` / `e2-standard-*`)*: Lack Intel AMX (`Advanced Matrix Extensions`) for `bfloat16` GEMM acceleration, resulting in `3x–5x` slower prefill and decode latency.
  2. *GCP C3 (`c3-standard-22`, Intel Sapphire Rapids)*: Provides dedicated hardware AMX (`amx_bf16`, `amx_tile`, `amx_int8`) and AVX-512 instructions on 4th Gen Intel Xeon Scalable processors.
- **Decision**: Provision a two-pool GKE Standard cluster (`llm-d-cpu-lab` in `us-west4-a`) with an `e2-standard-4` `system-pool` (`role=system`) for control-plane and router components, and a dedicated `c3-standard-22` (`22` vCPUs, `88 GiB` DDR5 RAM) `cpu-inference-pool` (`role=cpu-inference`) for vLLM model-serving replicas.
- **Consequences**:
  - Delivers **`0.6196s` median streaming TTFT** and **`40.48 tok/s`** single-stream decode throughput on CPU (`T01`).
  - Completely isolates the `llm-d-router-epp` Pod on `system-pool` from vLLM OpenMP CPU bursts on `cpu-inference-pool`.

---

## ADR-02: Two-Tier Deployment Profiles (`experimental-small` vs `official-cpu`)

- **Status**: Accepted & Verified ([`T09`](../tests/T09-infrastructure-consistency.md), [`T14`](../tests/T14-placement-capacity-and-hpa.md))
- **Context**: Upstream `llm-d` CPU reference guides target large `c3-highcpu-88` (`88` vCPU) nodes (`2–3` nodes = `176–264` vCPUs). To make the lab accessible on compact cloud footprints while retaining the exact upstream production topology, two declarative profiles are needed.
- **Decision**: Implement a two-tier Kustomize and Terraform profile architecture:
  1. **`experimental-small` (Active Default)**: `1 × e2-standard-4` system node + `1 × c3-standard-22` inference node (`26` vCPUs total) hosting `2` (scalable to `3`) vLLM decode pods (`6` vCPU request / `8` vCPU limit, `12–16 GiB` RAM each) serving `Qwen/Qwen2.5-0.5B-Instruct`.
  2. **`official-cpu` (Upstream Scale Reference)**: `1 × e2-standard-4` system node + `2–3 × c3-highcpu-88` inference nodes hosting `64`-vCPU, `64 GiB` vLLM pods serving `meta-llama/Llama-3.2-3B-Instruct`.
- **Consequences**:
  - Enables 100% live execution of all `16` verification scenarios (`T00`–`T15`) on a compact `26`-vCPU footprint while preserving the upstream reference manifests in [`deploy/model-server/overlays/official-cpu/`](../../deploy/model-server/overlays/official-cpu/).

---

## ADR-03: Model Selection (`Qwen/Qwen2.5-0.5B-Instruct` in `bfloat16`)

- **Status**: Accepted & Verified ([`T01`](../tests/T01-model-serving.md))
- **Context**: CPU memory bandwidth bounds autoregressive decode speed according to $T_{\text{step}} \approx \text{Weight Size} / \text{Memory Bandwidth}$. A `7B` or `8B` parameter model (`~15 GB` in `bf16`) would require `>150 ms/token` on CPU and `>10 seconds` to prefill an `800–1,100` token prefix-cache benchmark prompt.
- **Decision**: Select **`Qwen/Qwen2.5-0.5B-Instruct`** (`Qwen2ForCausalLM`) in `--dtype bfloat16` for the `experimental-small` profile, with `4 GiB` (`VLLM_CPU_KVCACHE_SPACE=4`) of PagedAttention KV cache per pod and `--block-size 64`.
- **Consequences**:
  - Fast `~0.80s` cold prefill on `~1,050`-token prompts makes warm prefix-cache hits (`0.6231s` TTFT, `97.62%` warm-only hit rate, `1.28x` speedup) clearly measurable above noise in `T03`, `T04`, and `T11`.
  - Requires no gated Hugging Face token (`HF_TOKEN`), ensuring frictionless reproducibility out of the box.

---

## ADR-04: Official Upstream vLLM CPU Container Image (`vllm/vllm-openai-cpu:v0.31.0`)

- **Status**: Accepted & Verified ([`T00`](../tests/T00-preflight.md), [`T01`](../tests/T01-model-serving.md), [`T04`](../tests/T04-precise-prefix-cache-routing.md))
- **Context**: `llm-d` `v1.0.0`'s `precise-prefix-cache-producer` and `token-producer` plugins require a vLLM model server that supports `--enable-scale-out`, the `POST /v1/*/render` tokenization endpoint, and ZeroMQ `KVEvents` (`PUB` on `:5556` and `ROUTER` replay on `:5559`).
- **Decision**: Standardize on the upstream **`docker.io/vllm/vllm-openai-cpu:v0.31.0`** (`linux/amd64`) image pinned in [`deploy/llm-d/versions.env`](../../deploy/llm-d/versions.env).
- **Consequences**:
  - Provides native Intel AMX/AVX-512 OneDNN kernels, Prometheus `/metrics`, ZeroMQ `KVEvents` publishing (`tcp://*:5556`) and replay (`tcp://*:5559`), and `/v1/completions/render` compatibility out of the box.

---

## ADR-05: Standalone Router Mode (`llm-d-router-standalone:v1.0.0`) over External Cloud Load Balancers

- **Status**: Accepted & Verified ([`T02`](../tests/T02-epp-routing-and-failover.md), [`T09`](../tests/T09-infrastructure-consistency.md))
- **Context**: Standard Kubernetes `Service` (`ClusterIP`) load balancing operates at L4 (TCP connections) and has zero visibility into HTTP request prompts, KV-cache state, or active vLLM token queues. Meanwhile, using an external GKE Gateway controller creates cloud load-balancing resources outside Terraform state.
- **Decision**: Deploy the official **`oci://ghcr.io/llm-d/charts/llm-d-router-standalone:v1.0.0`** Helm chart (`release: llm-d-router`), which runs `envoy-proxy` (`docker.io/envoyproxy/envoy:distroless-v1.33.2`) as a sidecar container alongside `epp` (`ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0`) connected via loopback gRPC `ext_proc` (`127.0.0.1:9002`), while keeping the GKE Gateway manifest optional in [`deploy/gateway/optional/`](../../deploy/gateway/optional/README.md).
- **Consequences**:
  - Enables per-request L7 routing (`x-went-into-resp-headers: true`, `4 / 6` balanced split across `2` pods vs `0 / 10` on a port-forwarded Kubernetes Service in `T02`) and automatic single-pod failover (`0.0` requests on unlabeled pod in `T02`).
  - Preserves `0` unmanaged GCP load balancers outside Terraform state (`T09`).

---

## ADR-06: Modular Helm Routing Profiles for Experimental Ablation

- **Status**: Accepted & Verified ([`T02`](../tests/T02-epp-routing-and-failover.md), [`T03`](../tests/T03-approximate-prefix-cache-routing.md), [`T04`](../tests/T04-precise-prefix-cache-routing.md), [`T06`](../tests/T06-flow-control-ab.md), [`T11`](../tests/T11-cache-routing-ablation.md), [`T12`](../tests/T12-overload-and-recovery.md))
- **Context**: Evaluating different `llm-d` routing algorithms requires switching EPP plugin configurations cleanly without rebuilding images or mutating base manifests by hand.
- **Decision**: Organize [`deploy/llm-d/`](../../deploy/llm-d/) into composable Helm values files:
  1. [`router-values.yaml`](../../deploy/llm-d/router-values.yaml) + [`cpu-overlays/experimental-small-router.values.yaml`](../../deploy/llm-d/cpu-overlays/experimental-small-router.values.yaml): `optimized-baseline` (`approx-prefix-cache-producer` + `prefix-cache-affinity-filter` calibrated to `peakPrefillThroughput: 350` + `token-load-scorer`).
  2. [`precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml): `precise-prefix-cache-producer` (`kvEventsConfig` ZMQ on `:5556`/`:5559` + `token-producer` `/v1/*/render`).
  3. [`flow-control-values.yaml`](../../deploy/llm-d/flow-control-values.yaml) + [`objectives.yaml`](../../deploy/llm-d/objectives.yaml): `flowControl` (`concurrency-detector` with `maxConcurrency: 2`) and `InferenceObjective` `v1` priority bands (`priority: 100`, `0`, `-10`).
  4. [`pd-disaggregation-values.yaml`](../../deploy/llm-d/pd-disaggregation-values.yaml): Prefill/Decode control-plane scheduling plugins (`T08`).
- **Consequences**:
  - Any routing mode can be activated deterministically via `ROUTER_MODE=<mode> ./scripts/deploy-llm-d.sh`, powering the controlled ablations in `T06` and `T11`.

---

## ADR-07: ZeroMQ `KVEvents` (`:5556` / `:5559`) + `/v1/*/render` for Precise Prefix-Cache Tracking

- **Status**: Accepted & Verified ([`T04`](../tests/T04-precise-prefix-cache-routing.md), [`T11`](../tests/T11-cache-routing-ablation.md))
- **Context**: Heuristic prefix-cache routing (`approx-prefix-cache-producer`) predicts cache locality from recent routing history and has no visibility into backend KV-block evictions.
- **Decision**: Configure every CPU vLLM pod with `--enable-scale-out`, `--enable-prefix-caching`, `--block-size 64`, and `--kv-events-config` (`publisher: zmq`, `endpoint: tcp://*:5556`, `replay_endpoint: tcp://*:5559`, `topic: kv@${POD_IP}:8000`), and configure EPP's `precise-prefix-cache-producer` (`discoverPods: true`, `port: 5556`, `topicFilter: "kv@"`) paired with `token-producer` (`/v1/*/render`).
- **Consequences**:
  - Proves that ZeroMQ KV-Events and `/v1/*/render` work natively on **CPU-only vLLM (`v0.31.0`)**, achieving an exact per-request match of `+1` render call, `+17` KV-block lookup hits, and `+1,088` predicted == `+1,088` actual vLLM cached tokens per warm request (`T04`).

---

## ADR-08: Dual-Layer Observability (Direct Authenticated Prometheus + GKE Managed Prometheus & Cloud Monitoring)

- **Status**: Accepted & Verified ([`T10`](../tests/T10-monitoring-and-telemetry.md))
- **Context**: Automated functional tests require immediate sub-second counter deltas (`Δ queries`, `Δ hits`), whereas operators require persistent time-series dashboards in Google Cloud Console.
- **Decision**:
  1. Deploy `PodMonitoring` CRDs ([`podmonitoring-vllm.yaml`](../../deploy/monitoring/podmonitoring-vllm.yaml) and [`monitoring-gke.values.yaml`](../../deploy/llm-d/monitoring-gke.values.yaml)) scraping vLLM (`:8000/metrics`) and RBAC-authenticated EPP (`:9090/metrics`) into GKE Managed Prometheus.
  2. Provision a `10`-widget (`12`-metric) Google Cloud Monitoring dashboard (`llm-d CPU Inference Lab (llm-d-cpu-lab)`) via Terraform ([`infra/terraform/monitoring.tf`](../../infra/terraform/monitoring.tf)).
  3. Scrape `/metrics` directly inside [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) for zero-lag per-test delta assertions, while validating live Cloud Monitoring time-series ingestion across all `12/12` metric types in `T10`.
- **Consequences**:
  - Eliminates `30–60s` GMP ingestion delays from slowing down individual test steps (`T01`–`T09`, `T11`–`T13`) while proving end-to-end Cloud Monitoring telemetry (`12/12` metric types verified active in `T10`).

---

## ADR-09: Two-Dimensional Audit Classification for CPU Prefill/Decode (P/D) Disaggregation

- **Status**: Accepted & Verified ([`T08`](../tests/T08-pd-disaggregation-feasibility.md))
- **Context**: Evaluating Prefill/Decode (P/D) disaggregation on CPU-only infrastructure requires distinguishing whether the test probe succeeded (`execution_status`) from whether the underlying capability is supported on CPU (`capability_status`).
- **Decision**: Deploy both the EPP P/D control-plane configuration ([`pd-disaggregation-values.yaml`](../../deploy/llm-d/pd-disaggregation-values.yaml)) and an in-cluster vLLM CPU data-plane probe ([`pd-probe-pod.yaml`](../../deploy/model-server/overlays/experimental-small/pd-experiment/pd-probe-pod.yaml)) testing `KVConnectorFactory` (`NixlConnector`, `PyNcclConnector`, `MooncakeConnector`, `LMCacheConnectorV1`), and report `execution_status: PASS`, `control_plane_pd_scheduling_status: PASS`, and `data_plane_kv_transfer_status / status: NOT_SUPPORTED`.
- **Consequences**:
  - Accurately documents that `llm-d`'s P/D control-plane plugins load and run on CPU (`PASS`), while `vllm-openai-cpu:v0.31.0` omits `nixl`/`ucx`/`mooncake`/`lmcache` transport libraries (`NOT_SUPPORTED`).
