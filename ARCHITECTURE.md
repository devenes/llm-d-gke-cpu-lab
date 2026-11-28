# Architecture: CPU-Only `llm-d` Distributed Inference on GKE

This document describes the end-to-end architecture of the CPU-only `llm-d` inference lab on Google Kubernetes Engine (GKE), including the Google Cloud infrastructure, Kubernetes control and data planes, request routing pipeline, prefix-cache-aware scheduling, traffic flow control, and Prefill/Decode (P/D) disaggregation analysis.

---

## 1. Pinned Component Matrix (Verified Live Digests)

All components are pinned to immutable upstream versions from the official `llm-d` `v1.0.0` release:

| Layer | Component | Pinned Version / Live Digest | Responsibility |
|---|---|---|---|
| **Cloud Infrastructure** | GKE Standard Cluster | `1.36.4-gke.1495002` (`us-west4-a`) | Managed Kubernetes control plane, VPC-native networking, Workload Identity, Managed Service for Prometheus (GMP) |
| **System Node Pool** | `system-pool` (`e2-standard-4`) | 1 node (`4` vCPU, `3920m` allocatable, `16` GB RAM) | Hosts cluster system components and the `llm-d-router-epp` Pod (Envoy sidecar + EPP) |
| **CPU Inference Node Pool** | `cpu-inference-pool` (`c3-standard-22`) | 1 node (`22` vCPU, `21875m` allocatable, `88` GB RAM, Intel Sapphire Rapids AMX) | Hosts CPU-only vLLM model-serving replicas (`role=cpu-inference`), expandable to `2-3x c3-highcpu-88` under `official-cpu` profile |
| **Gateway API Inference Extension** | GAIE CRDs | `v1.6.2` (`inference.networking.k8s.io/v1`) | Provides `InferencePool` CRD (`llm-d-router`) for grouping model-server endpoints and delegating endpoint selection to EPP |
| **llm-d Router CRDs** | `llm-d-router` CRDs | `v1.0.0` (`llm-d.ai/v1`) | Provides `InferenceObjective` (`poolRefs: [{name: llm-d-router}]`) and `InferenceModelRewrite` CRDs |
| **Standalone Data Plane (Sidecar)** | Envoy Proxy (`envoy-proxy`) | `docker.io/envoyproxy/envoy:distroless-v1.33.2` (`sha256:85500e28...`) | Runs in `sidecar` mode inside `llm-d-router-epp`, terminates HTTP `:8081` (Service port `:80`), invokes EPP via gRPC `ext_proc` (`127.0.0.1:9002`), and forwards to the selected vLLM Pod IP `:8000` |
| **Intelligent Endpoint Picker** | `llm-d-router-endpoint-picker` (`epp`) | `ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0` (`sha256:024188e9...`) | Tracks in-flight token load, subscribes to vLLM ZMQ KV-cache events, calls `/v1/*/render`, enforces flow control & priority bands, and scores candidate replicas |
| **CPU Model Server** | `vllm-openai-cpu` (`modelserver`) | `docker.io/vllm/vllm-openai-cpu:v0.31.0` (`sha256:495c84fe...`) | Runs CPU-only OpenAI-compatible inference (`/v1/completions`, `/v1/chat/completions`, `/v1/*/render`), exposes KV-cache metrics and ZMQ KV events (`:5556` PUB, `:5559` ROUTER replay) |
| **Model Profile (`experimental-small`)** | `Qwen/Qwen2.5-0.5B-Instruct` | BF16 (`Qwen2ForCausalLM`) | Ungated 0.5B dense causal LLM used for the compact 26-vCPU lab profile |
| **Model Profile (`official-cpu`)** | `meta-llama/Llama-3.2-3B-Instruct` | BF16 (`LlamaForCausalLM`) | Upstream `llm-d` reference CPU model profile (requires `HF_TOKEN` and `c3-highcpu-88` nodes) |

---

## 2. Google Cloud & GKE Infrastructure Architecture

All 24 direct Google Cloud resources are provisioned via Terraform in [`infra/terraform/`](infra/terraform/main.tf). Zero GPU or TPU resources exist in the project or cluster.

```mermaid
flowchart TB
  subgraph GCP["Google Cloud Platform (us-west4)"]
    subgraph VPC["Custom VPC: llm-d-cpu-lab-vpc (10.10.0.0/20)"]
      NAT["Cloud Router + Cloud NAT<br/>(Outbound HF & Registry Access)"]
      FW["Internal Firewall<br/>(TCP/UDP + ZMQ 5556-5559 + HTTP 80/8000/8081/9002/9090)"]

      subgraph GKE["GKE Standard Cluster: llm-d-cpu-lab (us-west4-a)"]
        subgraph SysPool["Node Pool: system-pool (e2-standard-4, 4 vCPU / 3920m allocatable)"]
          subgraph RouterPod["Pod: llm-d-router-epp (Service: llm-d-router-epp :80 / :9002 / :9090)"]
            Envoy["Container: envoy-proxy<br/>(Envoy :8081)"]
            EPP["Container: epp<br/>(Endpoint Picker :9002 / :9090)"]
          end
        end

        subgraph CpuPool["Node Pool: cpu-inference-pool (c3-standard-22, 22 vCPU / 21875m allocatable, Intel AMX)"]
          VLLM1["experimental-small-vllm-decode Pod 1<br/>(vLLM CPU :8000, ZMQ PUB :5556 / Replay :5559)"]
          VLLM2["experimental-small-vllm-decode Pod 2<br/>(vLLM CPU :8000, ZMQ PUB :5556 / Replay :5559)"]
          HFCache[("Node Shared HostPath<br/>/var/cache/huggingface")]
        end
      end
    end

    GMP["Google Cloud Managed Service for Prometheus<br/>+ Cloud Monitoring Dashboard"]
  end

  VLLM1 --- HFCache
  VLLM2 --- HFCache
  Envoy <-->|"gRPC ext_proc (localhost:9002)"| EPP
  Envoy -->|"Direct Pod IP Routing (:8000)"| VLLM1
  Envoy -->|"Direct Pod IP Routing (:8000)"| VLLM2
  EPP -.->|"Render Tokenization (POST :8000/v1/*/render)"| VLLM1
  EPP -.->|"Render Tokenization (POST :8000/v1/*/render)"| VLLM2
  EPP -.->|"ZMQ SUB Outbound (:5556) & Replay (:5559)"| VLLM1
  EPP -.->|"ZMQ SUB Outbound (:5556) & Replay (:5559)"| VLLM2
  GMP -.->|"PodMonitoring Scrape (:9090)"| EPP
  GMP -.->|"PodMonitoring Scrape (:8000)"| VLLM1
  GMP -.->|"PodMonitoring Scrape (:8000)"| VLLM2
```

---

## 3. Standalone Router Mode vs. GKE Gateway Controller Mode

### Why Standalone Router Mode is Default (`llm-d-router-standalone`)

In `llm-d` `v1.0.0`, the official Standalone Helm chart (`oci://ghcr.io/llm-d/charts/llm-d-router-standalone`) supports self-contained routing without external cloud load balancers:

1. **Standalone Sidecar Mode (Default in this lab)**:
   - Deploys `envoy-proxy` (`docker.io/envoyproxy/envoy:distroless-v1.33.2`) as a sidecar container inside the `llm-d-router-epp` Pod, exposed internally via `Service/llm-d-router-epp` (`port: 80 -> targetPort: 8081`).
   - Envoy's `envoy.filters.http.ext_proc` filter communicates over loopback (`localhost:9002`) with the `epp` container, which selects the optimal vLLM Pod IP and injects routing headers (`x-went-into-resp-headers: true` on responses).
   - Requires **zero external Google Cloud load balancers** outside Terraform state (verified in `T09` via `gcloud compute forwarding-rules list`), preserving strict Terraform ownership of all direct GCP infrastructure.

2. **Optional GKE Gateway Mode ([`deploy/gateway/optional/`](deploy/gateway/optional/README.md))**:
   - Uses a Kubernetes `Gateway` (`gatewayClassName: gke-l7-rilb`) and `HTTPRoute` bound to the `InferencePool`.
   - When applied, the GKE Gateway controller provisions Google Cloud load-balancing resources outside Terraform state. Kept disabled by default to maintain zero unmanaged GCP resources.

---

## 4. End-to-End Request Flow (`ext_proc` + Endpoint Picker)

Every OpenAI-compatible request (`/v1/completions` or `/v1/chat/completions`) traverses the following sequence:

```mermaid
sequenceDiagram
  autonumber
  participant Client as Client / Benchmark Runner
  participant Envoy as Envoy Sidecar (:8081 / Service :80)
  participant EPP as llm-d-router-epp (:9002)
  participant VLLM1 as vLLM CPU Replica 1 (:8000)
  participant VLLM2 as vLLM CPU Replica 2 (:8000)

  Client->>Envoy: POST /v1/chat/completions (x-llm-d-inference-objective, x-llm-d-inference-fairness-id)
  Envoy->>EPP: gRPC ext_proc RequestHeaders + RequestBody
  Note over EPP: 1. Match InferenceObjective (priority band 100 / 0 / -10)<br/>2. Admissibility check (Flow Control concurrency-detector)<br/>3. Prefix-Cache Affinity Filter & Token Load Scorer
  EPP-->>Envoy: ext_proc Response (Target Endpoint Pod IP:8000)
  Envoy->>VLLM1: Forward POST /v1/chat/completions to Selected Pod IP:8000
  VLLM1-->>Envoy: HTTP 200 OK (OpenAI Completion / SSE Stream)
  Envoy->>EPP: gRPC ext_proc ResponseHeaders + ResponseBody
  EPP-->>Envoy: Update in-flight token counters & add x-went-into-resp-headers: true
  Envoy-->>Client: HTTP 200 OK (x-went-into-resp-headers: true)
```

---

## 5. Approximate vs. Precise Prefix-Cache Routing Architecture

`llm-d` `v1.0.0` supports two prefix-cache routing architectures, both verified and compared via controlled ablation (`T03`, `T04`, `T11`):

### 5.1 Optimized Baseline (`approx-prefix-cache-producer`)
- Configured in [`deploy/llm-d/router-values.yaml`](deploy/llm-d/router-values.yaml).
- Uses four coordinated plugins:
  - `approx-prefix-cache-producer`: Hashes incoming prompt blocks in-memory and predicts cached token overlap per replica from recent routing history.
  - `inflight-load-producer`: Tracks active in-flight prefill and decode tokens per replica.
  - `prefix-cache-affinity-filter`: Routes to sticky cached replicas unless estimated prefill wait time exceeds the CPU-calibrated threshold (`peakPrefillThroughput: 350` tokens/sec, calibrated down from the `15,928` tok/s H100 GPU default).
  - `token-load-scorer`: Balances load across candidate endpoints based on active token queues.

### 5.2 Precise Prefix-Cache Routing (`precise-prefix-cache-producer`)
- Configured in [`deploy/llm-d/precise-prefix-cache-values.yaml`](deploy/llm-d/precise-prefix-cache-values.yaml).
- Replaces heuristic cache prediction with exact, real-time KV-block tracking:
  1. **Model-Server Tokenization (`token-producer` -> `/v1/*/render`)**: EPP calls the vLLM `/v1/completions/render` or `/v1/chat/completions/render` endpoint (enabled via `--enable-scale-out` on vLLM `v0.31.0`) to obtain exact token IDs without bundling Hugging Face tokenizers in the router.
  2. **ZMQ KV-Cache Events (`kvEventsConfig`)**: With `discoverPods: true`, EPP discovers each vLLM Pod IP and connects outbound to its ZMQ PUB socket (`port 5556`) and ROUTER replay socket (`port 5559`), receiving `BlockStored` and `BlockRemoved` events (`topicFilter: "kv@"`).
  3. **Exact Block Index (`kvBlockIndex`)**: EPP hashes 64-token blocks (`xxh64`) and looks up exact cached block counts per pod (`llm_d_epp_kv_cache_index_lookup_hits_total`), feeding exact cached token counts (`llm_d_epp_prefix_predicted_cached_tokens_sum`) into `prefix-cache-affinity-filter`.

```mermaid
flowchart LR
  subgraph Router["llm-d-router-epp Pod"]
    EPP["EPP: token-producer + precise-prefix-cache-producer<br/>+ kvBlockIndex (64-token xxh64 blocks)"]
  end

  subgraph ModelReplicas["vLLM CPU Model Replicas (--enable-scale-out --block-size 64)"]
    PodA["vLLM Pod A<br/>KV Cache Blocks: [B1..B17]"]
    PodB["vLLM Pod B<br/>KV Cache Blocks: []"]
  end

  EPP -->|"1. POST /v1/completions/render<br/>(Tokenize prompt into exact token_ids)"| PodA
  PodA -->|"2. ZMQ PUB (:5556) / Replay (:5559)<br/>BlockStored(kv@PodA:8000@...)"| EPP
  EPP ==>|"3. Exact Match (17 blocks = 1,088 tokens)<br/>Route Request -> Pod A"| PodA
```

---

## 6. Flow Control & Priority-Band Fairness (`T06` & `T12`)

Configured in [`deploy/llm-d/flow-control-values.yaml`](deploy/llm-d/flow-control-values.yaml) and [`deploy/llm-d/objectives.yaml`](deploy/llm-d/objectives.yaml):

- **Saturation Detection (`concurrency-detector`)**: Monitors in-flight requests per replica (`maxConcurrency: 2`, `headroom: 0.0`). When active requests reach `2` per replica (`4` across the 2-replica pool), the pool enters saturation (`llm_d_epp_flow_control_pool_saturation = 1.0`) and queues incoming requests in priority bands.
- **Priority Bands (`InferenceObjective` `llm-d.ai/v1`)**:
  - `premium-traffic` (`priority: 100`, `maxRequests: 50`): Matched via `x-llm-d-inference-objective: premium-traffic`. Dispatched ahead of lower-priority queues under CPU saturation.
  - `standard-traffic` (`priority: 0`, `maxRequests: 30`): Default workload band.
  - `best-effort-traffic` (`priority: -10`, `maxRequests: 6`): Background/batch traffic; requests exceeding queue capacity (`6`) are immediately shed with HTTP `429 Too Many Requests` (`x-llm-d-request-dropped-reason: rejected-saturated`).

---

## 7. Prefill/Decode (P/D) Disaggregation vs. CPU Reality (`T08`)

```mermaid
flowchart TB
  subgraph ControlPlane["Control Plane: llm-d-router-epp (Verified on CPU: PASS)"]
    EPP_PD["EPP pd-disaggregation-values.yaml<br/>always-disagg-pd-decider + disagg-profile-handler<br/>prefill-filter + decode-filter"]
  end

  subgraph DataPlane["Data Plane: vllm-openai-cpu:v0.31.0 (Audited Status: NOT_SUPPORTED)"]
    Factory["KVConnectorFactory.get_connector_class(NixlConnector)<br/>Class resolves in Python"]
    MissingDeps["Missing Transport Libraries in CPU Image:<br/>ModuleNotFoundError: No module named 'nixl' / 'ucx' / 'mooncake' / 'lmcache'<br/>+ CpuPlatform lacks NIXL RDMA buffer registration"]
    Factory --> MissingDeps
  end

  EPP_PD -.->|"Requires KV Transfer Connector"| Factory
```

See [`FEASIBILITY.md`](FEASIBILITY.md) for the full two-dimensional audit classification (`execution_status: PASS`, `capability_status: NOT_SUPPORTED`).

---

## 8. Deep-Dive Educational Curriculum & Reference Guides

For chapter-by-chapter architectural deep dives, consult:
- **[`docs/learning/README.md`](docs/learning/README.md)**: Complete 13-Chapter Technical Learning Guide (`01-llm-d-fundamentals.md` through `13-security-cost-and-operations.md`).
- **[`docs/tests/README.md`](docs/tests/README.md)**: Individual Test Documentation Catalog (`T00`–`T15`).
- **[`docs/reference/architecture-decisions.md`](docs/reference/architecture-decisions.md)**: Architecture Decision Records (`ADR-01` through `ADR-09`).
- **[`docs/reference/glossary.md`](docs/reference/glossary.md)** & **[`docs/reference/troubleshooting.md`](docs/reference/troubleshooting.md)**: Technical glossary and troubleshooting runbook.
