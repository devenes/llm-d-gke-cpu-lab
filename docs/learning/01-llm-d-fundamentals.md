# Chapter 01 — `llm-d` Fundamentals & Distributed Inference Concepts

This chapter introduces the core problem solved by [`llm-d`](https://github.com/llm-d/llm-d), explains why serving Large Language Models (LLMs) on Kubernetes differs fundamentally from serving traditional stateless web applications, defines the performance metrics used throughout this lab, and establishes the exact boundaries of what this CPU-only GKE project demonstrates.

---

## 1. What `llm-d` Is and the Problem It Solves

**`llm-d`** is an open-source, Kubernetes-native distributed LLM inference routing and orchestration framework built around the **Kubernetes Gateway API Inference Extension (GAIE)** and high-performance model servers such as **vLLM**.

In a traditional Kubernetes deployment, scaling an HTTP service is straightforward:
1. You package a stateless application in a `Deployment` with $N$ replicas.
2. You expose those replicas behind a Kubernetes `Service` (`ClusterIP` or `LoadBalancer`) or standard L7 Ingress.
3. Requests are distributed via round-robin or random connection balancing.

When you apply that same pattern to LLM inference replicas, three severe inefficiencies appear immediately:

1. **Broken Prefix-Cache Locality (Redundant Prefill Computation)**:
   - Modern LLM workloads—such as multi-turn chat, RAG pipelines, agentic workflows, and few-shot system prompts—repeatedly send long shared prompt prefixes (hundreds or thousands of tokens) across requests.
   - Each vLLM model-server replica caches the intermediate **Key-Value (KV) attention tensors** of previously processed prompt blocks in its own local memory (**Prefix Caching**).
   - A standard Kubernetes Service (`kube-proxy` at Layer 4 or a generic round-robin proxy at Layer 7) has no awareness of which replica holds the KV cache for a given prompt prefix. As demonstrated in [`T11`](../tests/T11-cache-routing-ablation.md), round-robin routing across just 2 replicas cut our prefix-cache hit rate from **`72.62%` down to `48.41%`** and increased warm 95th-percentile Time to First Token (TTFT) by **45%** (`1.010s` vs. `0.695s`).
2. **Token-Blind Load Balancing (Head-of-Line Blocking)**:
   - In stateless web apps, requests have roughly similar CPU cost, or active HTTP request count is a reasonable proxy for server load.
   - In LLM inference, one request might have a 30-token prompt and generate 8 tokens, while the next has a 1,500-token uncached prompt and generates 500 tokens. Routing by simple connection count or round-robin causes **head-of-line blocking** behind long prefill/decode jobs.
3. **Lack of Priority-Aware Overload Protection**:
   - When an inference pool is saturated by background batch requests, a naive proxy pushes all requests into the model servers' internal queues, causing interactive user requests to suffer multi-second latencies or timeouts.

`llm-d` solves these problems by introducing an **inference-aware data plane and control plane** between clients and vLLM replicas:
- **Envoy Proxy** intercepts OpenAI-compatible HTTP requests (`/v1/completions`, `/v1/chat/completions`) and delegates routing decisions over gRPC **External Processing (`ext_proc`)** to the **Endpoint Picker (EPP)**.
- **Endpoint Picker (EPP)** tracks each vLLM replica's cached prefix blocks (either via approximate history hashing or real-time ZMQ KV-cache events), monitors active in-flight token queues, enforces priority-band admission control (`InferenceObjective`), and instructs Envoy to forward the request directly to the optimal Pod IP.

---

## 2. Why LLM Inference Is Different: Prefill vs. Decode

Autoregressive Transformer inference executes in two distinct computational phases for every request:

```mermaid
flowchart LR
  subgraph Input["1. Client Prompt"]
    P["Prompt Tokens<br/>[t_1, t_2, ..., t_P]"]
  end

  subgraph Prefill["2. Prefill Phase (Parallel, Compute-Bound)"]
    PF["Compute Q, K, V matrices for all P prompt tokens in parallel<br/>Populate KV Cache Blocks<br/>Emit 1st output token (y_1)"]
  end

  subgraph Decode["3. Decode Phase (Sequential, Memory-Bandwidth-Bound)"]
    DC["Autoregressive Loop (step i = 2..G):<br/>Attend to cached K,V + previous token y_{i-1}<br/>Append new K,V to KV Cache<br/>Emit next token (y_i)"]
  end

  P -->|"Tokenization"| PF
  PF -->|"First Token Emitted (TTFT)"| DC
  DC -->|"Repeat per output token (ITL)"| DC
```

### 2.1 The Prefill Phase
- **What happens**: The model processes all $P$ input prompt tokens in a single forward pass, computing the Query ($Q$), Key ($K$), and Value ($V$) projections across every Transformer layer and storing the resulting $K$ and $V$ tensors in the **KV cache**. At the end of prefill, the model samples and emits the **first output token**.
- **Resource profile**: Matrix-matrix multiplication (`GEMM`) across the prompt sequence length. Even on CPUs with hardware matrix engines—such as the **Intel Advanced Matrix Extensions (`amx_bf16`)** on our GKE `c3-standard-22` (4th Gen Xeon Sapphire Rapids) node—prefill is **compute-bound**.
- **Impact of Prefix Caching**: If the first $C$ tokens of the prompt ($C \le P$) are already present in the selected replica's KV cache, vLLM skips computing $K$ and $V$ for those $C$ cached tokens and only computes attention over the remaining $P - C$ suffix tokens.

### 2.2 The Decode Phase
- **What happens**: After emitting the first token, the model generates subsequent tokens **one token at a time** ($y_2, y_3, \dots, y_G$). Each step takes only the newly generated token as input, reads the full model weights plus all prior $K$ and $V$ tensors from memory, appends the new token's $K, V$ entry, and emits the next token.
- **Resource profile**: Matrix-vector multiplication (`GEMV`). Because every decode step must read the model weights and KV cache from memory to produce a single token per sequence, decode is primarily **memory-bandwidth-bound** (and benefits from **continuous batching** across concurrent sequences so model weights are read once per step for $B$ active requests).

---

## 3. Core Performance & Telemetry Metrics Defined

Throughout this guide and the [`docs/tests/`](../tests/README.md) catalog, we measure and report the following metrics:

| Metric | Symbol / Unit | Exact Definition in This Lab | How It Is Measured |
|---|---|---|---|
| **Time to First Token (TTFT)** | `ttft_seconds` (s) | Elapsed wall-clock time from sending the HTTP `POST` request to receiving the first non-empty Server-Sent Events (`SSE`) token chunk (`data: {...}`). Dominated by network + queueing + **Prefill** time. | Client-side high-resolution timer (`time.perf_counter()`) in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) and server-side Prometheus histogram `vllm:time_to_first_token_seconds`. |
| **Inter-Token Latency (ITL) / Time Per Output Token (TPOT)** | `itl_mean_seconds` (s/tok) | Mean elapsed time between consecutive streamed token chunks after the first token: $\frac{T_{\text{last}} - \text{TTFT}}{N_{\text{chunks}} - 1}$. Reflects per-step **Decode** latency. | Client-side chunk timestamps in `stream_chat_completion()` (`~24.6 ms/token` steady-state in [`T01`](../tests/T01-model-serving.md)). |
| **End-to-End Request Latency (E2E)** | `total_seconds` (s) | Total elapsed time from sending the HTTP request until the stream completes (`data: [DONE]`). Equals $\text{TTFT} + \sum \text{ITL}$. | Client-side timer in `stream_chat_completion()`. |
| **Decode Token Throughput** | `decode_tokens_per_second` (tok/s) | Rate of token generation **during the decode phase only**, excluding TTFT: $\frac{\text{completion\_tokens} - 1}{\text{total\_seconds} - \text{TTFT}}$. | Reported in [`T01`](../tests/T01-model-serving.md) (`38.32`–`40.48 tok/s` for a single stream). |
| **System Output Token Throughput** | `output_token_throughput_tps` (tok/s) | Aggregate completion tokens generated across all concurrent workers divided by the total batch wall-clock time: $\frac{\sum \text{completion\_tokens}}{T_{\text{wall}}}$. Cross-checked against vLLM's `vllm:generation_tokens_total` counter delta. | Reported in [`T05`](../tests/T05-load-and-concurrency.md) (`17.93 tok/s` at concurrency `1` scaling to `224.65 tok/s` at concurrency `16`). |
| **Prefix Cache Hit Rate** | `hit_rate` (`0.0`–`1.0` / `%`) | Ratio of prompt tokens served from vLLM's local block cache to total prompt tokens queried: $\frac{\Delta \text{vllm:prefix\_cache\_hits\_total}}{\Delta \text{vllm:prefix\_cache\_queries\_total}}$. | Computed from per-pod Prometheus counter deltas before and after each test phase (`T03`, `T04`, `T05`, `T11`). |
| **Percentile Latencies (`p50`, `p95`)** | Seconds (s) | The 50th percentile (median) and 95th percentile (tail latency) across a batch of requests. Tail latency (`p95`) is especially sensitive to cache misses and queue saturation. | Computed deterministically via `percentile()` in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py). |

---

## 4. The Role of KV Cache and Why Prefix Reuse Matters

In a Transformer with $L$ layers, $H_{kv}$ key/value attention heads, and head dimension $D_h$, each token requires storing both a Key vector and a Value vector at every layer:

$$\text{Bytes per token} = 2 \times L \times H_{kv} \times D_h \times \text{sizeof(dtype)}$$

In vLLM:
- The KV cache is partitioned into fixed-size **blocks** (`--block-size=64` tokens in our deployment).
- Each block is identified by a cryptographic or fast non-cryptographic hash of its token IDs **plus** the hash of all preceding blocks in the sequence (forming a prefix tree / radix tree of 64-token blocks).
- When a new request arrives at a vLLM replica with `--enable-prefix-caching`, vLLM hashes the prompt in 64-token chunks. For every full 64-token block that matches an existing block in that replica's RAM (`VLLM_CPU_KVCACHE_SPACE=4` GiB in `experimental-small`), vLLM **reuses the cached K and V tensors** without recomputing attention for those tokens.

**Why this requires `llm-d` at the routing layer**:
Because each vLLM Pod maintains its own independent KV cache in container memory, a cached prefix on `Pod A` provides **zero benefit** if the router sends the follow-up request to `Pod B`. `llm-d` bridges this gap by making the router KV-cache-aware.

---

## 5. Where Kubernetes Ends and `llm-d` Begins

| Concern | Standard Kubernetes Responsibility | `llm-d` Inference Layer Responsibility |
|---|---|---|
| **Process Lifecycle** | Schedules `Deployment` Pods onto nodes matching `nodeSelector: { role: cpu-inference }`, restarts failed containers, runs `livenessProbe` / `readinessProbe` / `startupProbe`. | Watches `InferencePool` endpoints (`llm-d-epp`) and immediately excludes pods whose labels or readiness states change (`T02`). |
| **Network Connectivity** | Assigns Pod IPs (`10.20.0.0/16`) and Service VIPs (`10.30.0.0/20`). | Terminates HTTP at Envoy (`:8081`), inspects the OpenAI JSON payload via gRPC `ext_proc` (`:9002`), and forwards directly to the chosen Pod IP (`10.20.1.x:8000`). |
| **Load Distribution** | `kube-proxy` distributes new TCP connections across backing pods without inspecting HTTP payloads or model state. | Scores candidate pods using **Prefix-Cache Affinity** (approximate or ZMQ-indexed precise) combined with **In-Flight Token Load Scoring** (`peakPrefillThroughput: 350`). |
| **Overload & QoS** | Pod-level CPU/memory cgroup limits and coarse HPA CPU autoscaling. | Request-level **Flow Control** (`concurrency-detector`) and **`InferenceObjective` Priority Bands** (`100`, `0`, `-10`) with deterministic HTTP `429` shedding (`rejected-saturated`). |

---

## 6. What This Project Demonstrates—and What It Does Not

### What This Lab Demonstrates (Verified & Empirically Tested)
- **100% CPU-Only `llm-d` `v1.0.0` Deployment on GKE**: Provisioned via Terraform (`24` resources, `0` GPUs/TPUs) using an Intel Sapphire Rapids (`c3-standard-22`) inference node and an `e2-standard-4` system node ([`T00`](../tests/T00-preflight.md), [`T09`](../tests/T09-infrastructure-consistency.md)).
- **OpenAI-Compatible CPU Inference**: Serving `Qwen/Qwen2.5-0.5B-Instruct` in `bfloat16` on `vllm-openai-cpu:v0.31.0` at `38`–`40 tok/s` single-stream decode speed and up to `224.65 tok/s` aggregate throughput at concurrency `16` ([`T01`](../tests/T01-model-serving.md), [`T05`](../tests/T05-load-and-concurrency.md)).
- **Envoy + EPP Intelligent Routing & Failover**: Verified `ext_proc` header injection (`x-went-into-resp-headers: true`) and zero-error failover when an endpoint label is removed ([`T02`](../tests/T02-epp-routing-and-failover.md)).
- **Approximate & Precise Prefix-Cache Routing**: Verified `97.62%` warm-only cache hit rate (`1.28x` TTFT speedup) in [`T03`](../tests/T03-approximate-prefix-cache-routing.md), exact request-level correlation of `/v1/completions/render` + ZMQ KV events (`+17` blocks = `1,088` predicted == `1,088` actual vLLM hits) in [`T04`](../tests/T04-precise-prefix-cache-routing.md), and a 3-way controlled ablation against L4 round-robin in [`T11`](../tests/T11-cache-routing-ablation.md).
- **Flow Control, Priority Bands & Overload Recovery**: Verified A/B priority protection (`priority: 100` vs. `-10`) in [`T06`](../tests/T06-flow-control-ab.md) and 18-request burst shedding + recovery in [`T12`](../tests/T12-overload-and-recovery.md).
- **Kubernetes Scaling, HPA, and Capacity Limits**: Verified manual scaling (`1 -> 2 -> 3`) and continuous-traffic resilience during pod deletion and `replicas: 2` rolling updates ([`T07`](../tests/T07-scaling-and-recovery.md)), plus live HPA rescaling (`2 -> 3 -> 2`) and the exact `maxSurge: 1` scheduling block at `replicas: 3` on a single 22-vCPU node ([`T14`](../tests/T14-placement-capacity-and-hpa.md)).

### What This Lab Does Not Demonstrate
- **Production GPU/TPU Performance or SLOs**: This lab runs a compact `0.5B` model on CPU for architectural learning; its latency and throughput numbers are not representative of multi-billion-parameter GPU deployments.
- **CPU Prefill/Decode (P/D) Data-Plane KV Transfer (`NOT_SUPPORTED`)**: While EPP's P/D control-plane plugins load on CPU, `vllm-openai-cpu:v0.31.0` does not include `nixl`, `ucx`, `mooncake`, or `lmcache` KV-transfer libraries ([`T08`](../tests/T08-pd-disaggregation-feasibility.md)).
- **Node-Failure High Availability**: Because the active `experimental-small` profile runs a single `c3-standard-22` inference node (`inference_max_nodes = 1`), co-locating 2–3 vLLM pods on that node protects against Pod crashes (`T07`) but not against loss of the underlying GCE VM.
- **General Superiority of Precise over Approximate Routing in Non-Evicting Workloads**: Our 12-request `T11` study proves that both cache-aware strategies beat L4 round-robin (`~72.6%` vs. `48.41%` hit rate), but because all 3 prefixes fit in memory without eviction, Approximate and Precise achieved identical hit counts (`5,760` tokens).

---

**Next Chapter**: [**Chapter 02 — Platform Architecture on Google Kubernetes Engine**](./02-platform-architecture.md)
