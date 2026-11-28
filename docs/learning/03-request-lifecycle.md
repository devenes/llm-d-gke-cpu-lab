# Chapter 03 — End-to-End Request Lifecycle

This chapter traces a single OpenAI-compatible inference request (`POST /v1/chat/completions`) step by step through every network hop, proxy filter, scheduling plugin, model-server execution stage, and telemetry counter in our GKE environment.

---

## 1. Overview of the Nine Lifecycle Stages

When a client sends an inference request to the `llm-d` router in this lab, the request passes through nine distinct stages:

1. **Stage 1 — Client HTTP Request Construction**
2. **Stage 2 — Kubernetes `Service/llm-d-router-epp` Ingress (`:80 -> :8081`)**
3. **Stage 3 — Envoy Proxy & gRPC External Processing (`ext_proc`) Interception**
4. **Stage 4 — Endpoint Picker (EPP) Admission, Tokenization & Scoring**
5. **Stage 5 — Target Endpoint Selection & Direct Pod-IP Forwarding**
6. **Stage 6 — vLLM Request Admission & Prefix-Cache Block Lookup**
7. **Stage 7 — CPU Prefill & Autoregressive Decode Execution (Intel AMX)**
8. **Stage 8 — Server-Sent Events (SSE) Token Streaming & Response Header Injection**
9. **Stage 9 — Prometheus Counter Updates, ZMQ KV Events & Cloud Monitoring Ingestion**

Crucially:
- **Envoy and EPP never execute neural network inference.** They inspect metadata and prompt tokens, enforce admission/priority policies, and choose *which* vLLM Pod IP should execute the request.
- **vLLM (`modelserver`) executes all tokenization, KV-cache tensor management, prefill attention, and autoregressive token decoding.**

---

## 2. Step-by-Step Trace Through the System

### Stage 1: Client HTTP Request Construction
A client (or [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py)) sends an HTTP `POST` request to `/v1/chat/completions`:

```http
POST /v1/chat/completions HTTP/1.1
Host: 127.0.0.1:18080
Content-Type: application/json
x-llm-d-inference-objective: premium-traffic
x-llm-d-inference-fairness-id: tenant-premium

{
  "model": "Qwen/Qwen2.5-0.5B-Instruct",
  "messages": [
    {"role": "user", "content": "Explain Kubernetes prefix-cache routing in one sentence."}
  ],
  "max_tokens": 20,
  "temperature": 0.0,
  "stream": true
}
```

- **Standard OpenAI body**: Specifies `model`, `messages`, `max_tokens`, `temperature`, and `stream: true`.
- **Optional `llm-d` headers**:
  - `x-llm-d-inference-objective`: Maps the request to an [`InferenceObjective`](../../deploy/llm-d/objectives.yaml) (`premium-traffic` -> priority `100`, `standard-traffic` -> priority `0`, or `best-effort-traffic` -> priority `-10`).
  - `x-llm-d-inference-fairness-id`: Identifies the tenant or workload stream for round-robin fairness within a priority band (`round-robin-fairness-policy`).

### Stage 2: Router Service (`Service/llm-d-router-epp`)
- Because the cluster uses internal `ClusterIP` services (`10.30.1.73:80`), the client reaches `Service/llm-d-router-epp` either from inside the cluster VPC or via `kubectl port-forward svc/llm-d-router-epp <local_port>:80`.
- `Service/llm-d-router-epp` maps Service port `80` (defined in `router.extraServicePorts` in [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml#L6-L10)) to `targetPort: 8081` on the `llm-d-router-epp` Pod running on `system-pool`.

### Stage 3: Envoy Proxy & gRPC `ext_proc` Interception
- Inside the `llm-d-router-epp` Pod, the **`envoy-proxy`** container (`docker.io/envoyproxy/envoy:distroless-v1.33.2`) accepts the TCP connection on `:8081`.
- Envoy's HTTP filter chain includes the `envoy.filters.http.ext_proc` filter, configured to open a bidirectional gRPC stream to `127.0.0.1:9002` (the **`epp`** container in the same Pod).
- Envoy buffers the incoming HTTP request headers and JSON request body and sends `ProcessingRequest` messages (`request_headers` and `request_body`) over loopback gRPC to `epp`.

### Stage 4: EPP Routing Decision (Flow Control + Prefix Affinity + Load Scoring)
When the `epp` container receives the `ext_proc` request on `:9002`, it runs its configured plugin pipeline:

1. **Candidate Endpoint Discovery**:
   - EPP watches the `InferencePool` (`llm-d-router`) and all Pods matching `llm-d.ai/guide: optimized-baseline` in namespace `llm-d-cpu-lab`.
   - Only Pods with `Ready == True` are placed in the candidate set (reflected by gauge `llm_d_epp_ready_endpoints`).
2. **Objective & Flow-Control Evaluation (when `flowControl` feature gate is enabled, as in `T06`/`T12`)**:
   - Resolves `x-llm-d-inference-objective` against active `InferenceObjective` resources to determine the numeric priority (`100`, `0`, or `-10`).
   - Checks `concurrency-detector` (`maxConcurrency: 2` per replica). If all replicas are at capacity, the request enters the priority band queue (`llm_d_epp_flow_control_queue_size`).
   - If the priority band queue is full (e.g., `maxRequests: "6"` for `best-effort-traffic`), EPP immediately instructs Envoy to return **HTTP `429 Too Many Requests`** with header `x-llm-d-request-dropped-reason: rejected-saturated` and increments `llm_d_epp_flow_control_req_enqueue_attempts_total{outcome="RejectedCapacity"}`.
3. **Prefix-Cache Affinity Estimation**:
   - **In `optimized-baseline` mode (`T03`, `T05`, `T11` Arm 2)**: `approx-prefix-cache-producer` hashes the prompt text into chunks and checks its in-memory history of recently routed requests to estimate how many prompt tokens each replica currently has cached.
   - **In `precise-prefix-cache` mode (`T04`, `T11` Arm 3)**: `token-producer` sends `POST /v1/completions/render` (or `/v1/chat/completions/render`) to a vLLM pod to obtain exact `token_ids`, hashes each 64-token block using `xxh64`, and queries `kvBlockIndex` (populated by real-time ZMQ `BlockStored` / `BlockRemoved` events from port `5556`) to count exact cached blocks per pod (`llm_d_epp_kv_cache_index_lookup_hits_total`).
4. **Affinity Filter & Token Load Scorer**:
   - `prefix-cache-affinity-filter` checks whether any replica holds cached prefix tokens for this request. If a replica holds cached tokens **and** its estimated prefill queue wait time (calculated using our CPU-calibrated `peakPrefillThroughput: 350` tok/s) is below the saturation threshold, the filter narrows the candidate list to the cached replica(s).
   - `token-load-scorer` (or `queue-scorer` + `kv-cache-utilization-scorer` + `prefix-cache-scorer` in `flow-control` mode) scores the remaining candidates and selects the winning Pod IP (e.g., `10.20.1.31:8000`).

### Stage 5: Endpoint Selection & Direct Pod-IP Forwarding
- EPP replies to Envoy on the gRPC `ext_proc` stream with a `ProcessingResponse` that sets the target upstream endpoint header/metadata to the chosen vLLM Pod's direct IP and port (`10.20.1.31:8000`).
- Envoy forwards the `POST /v1/chat/completions` request directly to `10.20.1.31:8000`, bypassing `kube-proxy` round-robin entirely.

### Stage 6: vLLM Request Admission & Prefix-Cache Lookup
- The selected vLLM container (`docker.io/vllm/vllm-openai-cpu:v0.31.0`) receives the HTTP request on port `8000`.
- vLLM applies the `Qwen/Qwen2.5-0.5B-Instruct` chat template, tokenizes the prompt into $P$ token IDs, and increments `vllm:prefix_cache_queries_total` by $P$.
- vLLM's block manager divides the prompt into 64-token blocks (`--block-size=64`) and checks its local CPU KV cache (`VLLM_CPU_KVCACHE_SPACE=4` GiB):
  - For every matching 64-token block ($H$ tokens total), vLLM increments `vllm:prefix_cache_hits_total` by $H$ and skips attention computation for those tokens.
  - For any newly allocated blocks, if ZMQ KV events are enabled, vLLM publishes a `BlockStored` message on ZMQ PUB port `5556` (`topic: kv@<POD_IP>:8000@Qwen/Qwen2.5-0.5B-Instruct`).

### Stage 7: CPU Prefill & Autoregressive Decode
- **Prefill**: vLLM runs the forward pass over the uncached prompt tokens ($P - H$) using Intel OneDNN/AMX `bfloat16` kernels across its 6 assigned vCPUs (`requests.cpu: 6`), producing the first output token and recording `vllm:time_to_first_token_seconds`.
- **Decode**: On each subsequent iteration, vLLM steps all running sequences (`vllm:num_requests_running`, up to `--max-num-seqs=8`), appending 1 token per step until `max_tokens` (`20`) or `<|im_end|>` is reached.

### Stage 8: Token Streaming & `ext_proc` Response Header Injection
- Because `stream: true` was requested, vLLM streams each generated token immediately as an HTTP chunked Server-Sent Event (`Content-Type: text/event-stream; charset=utf-8`):
  ```text
  data: {"id":"chatcmpl-...","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"Prefix"}}]}
  ```
- As response headers pass back through Envoy to the client, Envoy invokes EPP's `response_headers` phase on the `ext_proc` stream.
- EPP injects the response header **`x-went-into-resp-headers: true`** (verified on `10/10` router requests in [`T02`](../tests/T02-epp-routing-and-failover.md) and `0/10` direct Kubernetes Service requests) and updates its in-flight token accounting when the stream finishes.

### Stage 9: Metrics & Observable Events
At completion of the request, the following observable state changes occur simultaneously:

| Component | Endpoint | Observable Metric / Event Updated |
|---|---|---|
| **vLLM (`modelserver`)** | `:8000/metrics` | `vllm:request_success_total` (`+1`), `vllm:prompt_tokens_total` (`+P`), `vllm:generation_tokens_total` (`+G`), `vllm:prefix_cache_queries_total` (`+P`), `vllm:prefix_cache_hits_total` (`+H`), `vllm:time_to_first_token_seconds_bucket` |
| **vLLM ZMQ Publisher** | `tcp://*:5556` | Publishes `BlockStored` events for any newly populated 64-token KV blocks |
| **EPP (`epp`)** | `:9090/metrics` | `llm_d_epp_request_total` (`+1`), `llm_d_epp_prefix_predicted_cached_tokens_sum`, `llm_d_epp_kv_cache_index_lookup_hits_total` (in precise mode), `llm_d_epp_flow_control_req_dispatch_attempts_total` (in flow-control mode) |
| **GKE Managed Prometheus** | Cloud Monitoring API | Scrapes `:9090/metrics` every `10s` and `:8000/metrics` every `15s`, writing to `prometheus.googleapis.com/*` time series ([`T10`](../tests/T10-monitoring-and-telemetry.md)) |

---

**Previous Chapter**: [**Chapter 02 — Platform Architecture on Google Kubernetes Engine**](./02-platform-architecture.md)  
**Next Chapter**: [**Chapter 04 — Standalone Router: Envoy Proxy & Endpoint Picker (EPP)**](./04-router-envoy-epp.md)
