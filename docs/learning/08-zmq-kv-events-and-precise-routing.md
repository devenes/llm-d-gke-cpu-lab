# Chapter 08 — ZMQ KV Events, `/v1/*/render`, and Precise Prefix-Cache Routing

This chapter provides a deep technical walkthrough of **Precise Prefix-Cache Routing** ([`deploy/llm-d/precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml)), explaining how vLLM's `--enable-scale-out` `/v1/*/render` endpoints and ZeroMQ (`ZMQ`) KV-event publishers allow the `llm-d` Endpoint Picker (`epp`) to maintain an exact, real-time block index of every replica's KV cache on CPU.

> [!IMPORTANT]
> **Metadata Communication vs. Tensor Transfer**:
> Do not confuse **ZMQ KV-Cache Events** (which work on CPU and are verified in [`T04`](../tests/T04-precise-prefix-cache-routing.md) and [`T11`](../tests/T11-cache-routing-ablation.md)) with **Prefill/Decode (P/D) KV Tensor Transfer** (`NOT_SUPPORTED` on CPU in [`T08`](../tests/T08-pd-disaggregation-feasibility.md)).
> - **ZMQ KV Events (`T04`)** send lightweight **metadata notifications** (a few hundred bytes containing 64-bit block hashes like `BlockStored` / `BlockRemoved`) from vLLM to the router so the router knows which Pod *already has* a prefix in its local RAM.
> - **P/D KV Tensor Transfer (`T08`)** copies multi-megabyte or multi-gigabyte **raw $K, V$ floating-point tensors** between separate Prefill and Decode worker Pods over RDMA/NVLink/NIXL.

---

## 1. Why Precise Routing Needs Two Signals: Tokenization + Cache Events

Suppose a client sends a chat completion request to the router:
```json
{
  "model": "Qwen/Qwen2.5-0.5B-Instruct",
  "messages": [
    {"role": "system", "content": "You are an expert Kubernetes infrastructure architect..."},
    {"role": "user", "content": "Summarize question #1."}
  ]
}
```
Meanwhile, `vLLM Pod A` has cached 17 blocks of 64 tokens (`token_ids`) in its internal block manager.

For the router (`epp`) to know with 100% mathematical certainty whether `vLLM Pod A` holds the KV blocks for this incoming JSON request, `epp` must solve two problems:
1. **Exact Chat-Template & BPE Tokenization**: vLLM does not hash raw JSON strings; it first renders the `messages` array through the model's Jinja2 `chat_template` (injecting special tokens like `<|im_start|>system\n...<|im_end|>`) and runs the Hugging Face Byte-Pair Encoding (BPE) tokenizer to produce an array of integer `token_ids`, then groups those `token_ids` into 64-token blocks. If `epp` does not produce the **exact same `token_ids`**, its block hashes will never match vLLM's block hashes.
2. **Real-Time Replica Block State**: `epp` must know the exact set of 64-token block hashes currently resident in `Pod A`'s and `Pod B`'s memory, including blocks added during inference and blocks evicted when memory fills up.

`llm-d` `v1.0.0` solves Problem 1 with **`/v1/*/render`** and Problem 2 with **ZMQ KV Events**.

---

## 2. Role of `/v1/completions/render` and `/v1/chat/completions/render`

In vLLM `v0.31.0`, passing the flag **`--enable-scale-out`** ([`patch-vllm.yaml`](../../deploy/model-server/overlays/experimental-small/patch-vllm.yaml#L14)) exposes two lightweight preprocessing endpoints on port `8000`:
- `POST /v1/completions/render`
- `POST /v1/chat/completions/render`

When `epp`'s **`token-producer`** plugin receives an incoming inference request, it forwards the request body to `/v1/*/render` on one of the model servers. vLLM applies the exact Jinja chat template and tokenizer loaded from `/var/cache/huggingface` and returns the tokenized representation (including `token_ids`) in milliseconds—**without** allocating KV cache or running the neural network.

In [`T04-precise-prefix-cache.json`](../../artifacts/test-results/audit-2026-10-22/T04-precise-prefix-cache.json#L40-L71), we verified `/v1/completions/render` directly against both CPU replicas (`87nlp` and `vc7ns`) before testing the router:
- Both pods returned `HTTP 200 OK` (`0.5688s` / `0.5700s`) with the exact 6-token array `[68833, 1064, 9252, 6500, 3141, 1779]` for `"Verify deterministic CPU render tokenization."`.

---

## 3. High-Level ZMQ Subscription Flow (`ports 5556` & `5559`)

### 3.1 vLLM Side (`patch-vllm.yaml`)
Each vLLM Pod is configured with:
```yaml
            - "--block-size=64"
            - "--kv-events-config"
            - '{"enable_kv_cache_events":true,"publisher":"zmq","endpoint":"$(KV_EVENTS_ENDPOINT)","replay_endpoint":"$(KV_EVENTS_REPLAY_ENDPOINT)","topic":"kv@$(POD_IP):$(POD_PORT)@Qwen/Qwen2.5-0.5B-Instruct"}'
```
where:
- `KV_EVENTS_ENDPOINT = "tcp://*:5556"`: A ZeroMQ **`PUB` (Publish)** socket that broadcasts live KV-cache lifecycle events (`BlockStored`, `BlockRemoved`, `AllBlocksCleared`) tagged with the topic `kv@10.20.1.23:8000@Qwen/Qwen2.5-0.5B-Instruct`.
- `KV_EVENTS_REPLAY_ENDPOINT = "tcp://*:5559"`: A ZeroMQ **`ROUTER` (Replay)** socket that buffers recent sequence numbers so that if `epp` restarts or misses a packet, it can request a replay of missed events.

### 3.2 EPP Side (`precise-prefix-cache-values.yaml`)
In [`deploy/llm-d/precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml#L34-L51), `precise-prefix-cache-producer` configures:
```yaml
          - type: precise-prefix-cache-producer
            parameters:
              tokenProcessorConfig:
                blockSizeTokens: 64
                hashAlgorithm: xxh64
              speculativeIndexing: true
              indexerConfig:
                kvBlockIndexConfig:
                  enableMetrics: true
              kvEventsConfig:
                engineType: "vllm"
                topicFilter: "kv@"
                concurrency: 4
                discoverPods: true
                podDiscoveryConfig:
                  socketPort: 5556
                  replaySocketPort: 5559
```

With `discoverPods: true` and `endpoint-notification-source`, whenever a vLLM Pod joins the `InferencePool`, `epp` automatically opens an outbound ZMQ `SUB` connection to `tcp://<POD_IP>:5556` and `DEALER` replay connection to `tcp://<POD_IP>:5559`.
- When `2` vLLM replicas are Ready, `epp`'s Prometheus gauge **`llm_d_epp_kv_cache_events_active_subscribers`** reports **`2.0`** (verified in both `T04` and `T10`).

```mermaid
sequenceDiagram
  autonumber
  participant Client as Client
  participant Envoy as Envoy Sidecar (:8081)
  participant EPP as EPP (token-producer + kvBlockIndex)
  participant PodA as vLLM Pod A (87nlp :8000 / ZMQ :5556)
  participant PodB as vLLM Pod B (vc7ns :8000 / ZMQ :5556)

  Note over EPP,PodB: Startup: EPP discovers Pod A & Pod B;<br/>subscribes to tcp://PodA:5556 & tcp://PodB:5556<br/>(llm_d_epp_kv_cache_events_active_subscribers = 2.0)

  Client->>Envoy: Cold Request t04-req-0 (1,156 tokens: 17 shared blocks + suffix)
  Envoy->>EPP: gRPC ext_proc RequestBody
  EPP->>PodA: POST /v1/completions/render
  PodA-->>EPP: token_ids (1,156 tokens -> 18 xxh64 64-token blocks)
  Note over EPP: kvBlockIndex lookup: 0 hits on Pod A, 0 hits on Pod B.<br/>Selects Pod A (87nlp).
  EPP-->>Envoy: Route to Pod A (10.20.1.23:8000)
  Envoy->>PodA: POST /v1/chat/completions
  PodA--)EPP: ZMQ PUB (:5556) BlockStored events (+36 admissions incl. speculative)
  PodA-->>Client: HTTP 200 OK (1.122s latency)

  Client->>Envoy: Warm Request t04-req-1 (Same 17-block prefix + new suffix)
  Envoy->>EPP: gRPC ext_proc RequestBody
  EPP->>PodB: POST /v1/completions/render (+1.0 render call)
  PodB-->>EPP: token_ids (1,156 tokens)
  Note over EPP: kvBlockIndex lookup:<br/>+17.0 block hits on Pod A = 1,088 predicted cached tokens!<br/>0 hits on Pod B.
  EPP-->>Envoy: Route to Pod A (10.20.1.23:8000)
  Envoy->>PodA: POST /v1/chat/completions
  Note over PodA: vLLM reuses 17 cached blocks:<br/>vllm:prefix_cache_hits_total += 1,088!
  PodA-->>Client: HTTP 200 OK (0.899s p50 warm latency)
```

---

## 4. Correlating Block Indexes, Request IDs, and Actual Cache Hits (`T04`)

In [`T04`](../tests/T04-precise-prefix-cache-routing.md) ([`audit-2026-10-22/T04-precise-prefix-cache.json`](../../artifacts/test-results/audit-2026-10-22/T04-precise-prefix-cache.json#L72-L163)), our test runner scraped both EPP (`:9090/metrics`) and all vLLM Pods (`:8000/metrics`) immediately before and after **each individual request** (`t04-req-0` through `t04-req-5`):

| Request ID | Phase | Selected Pod | `epp_render_calls_delta` | `epp_kv_messages_received_delta` | `epp_kv_index_admissions_delta` | `epp_kv_lookup_hits_blocks_delta` | `epp_predicted_cached_tokens_delta` | `vllm_actual_prefix_queries_delta` | `vllm_actual_prefix_hits_delta` | Latency (s) |
|---|---|---|---|---|---|---|---|---|---|---|
| `t04-req-0` | `cold_seed` | `87nlp` | `+1.0` | `+1.0` | `+36.0` | `0.0` | `0.0` | `1,156.0` | `0.0` | `1.1220` |
| `t04-req-1` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | `1,156.0` | **`1,088.0`** | `1.0240` |
| `t04-req-2` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | `1,156.0` | **`1,088.0`** | `0.8993` |
| `t04-req-3` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | `1,156.0` | **`1,088.0`** | `0.8920` |
| `t04-req-4` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | `1,156.0` | **`1,088.0`** | `0.8751` |
| `t04-req-5` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | `1,156.0` | **`1,088.0`** | `0.9094` |

### How the Math Connects
1. Each request has **`1,156` total prompt tokens** (`vllm_actual_prefix_queries_delta = 1156.0`).
2. The first **`1,088` tokens** ($\frac{1088}{64} = 17.0$ full 64-token blocks) are identical across `t04-req-0` through `t04-req-5`. The final `68` tokens (`1,156 - 1,088 = 68`, spanning 1 full block + 4 trailing tokens) contain the unique per-request suffix (`Question #i`).
3. On `t04-req-0`, `18` blocks are indexed speculatively by EPP (`speculativeIndexing: true`) and `18` blocks are confirmed via ZMQ `BlockStored` from `87nlp` (`18 + 18 = 36.0` index admissions).
4. On `t04-req-1..5`, EPP looks up the `18` blocks of the new prompt in `kvBlockIndex`:
   - The first **`17.0` blocks** match `87nlp` (`epp_kv_lookup_hits_blocks_delta = 17.0`).
   - EPP multiplies $17 \text{ blocks} \times 64 \text{ tokens/block} = \mathbf{1,088.0}$ predicted cached tokens (`epp_predicted_cached_tokens_delta = 1088.0`).
   - EPP routes the request to `87nlp`, where vLLM reports an actual cache hit delta of **`1,088.0` tokens** (`vllm_actual_prefix_hits_delta = 1088.0`).

### Why This Equality Is Specific Evidence—Not a Universal Guarantee
In `T04`, requests were sent sequentially (`1` at a time) with no concurrent cache evictions. In a high-concurrency production cluster:
- A block that was present in `kvBlockIndex` at the millisecond `epp` scored the request could be evicted by vLLM a few milliseconds later before Envoy's forwarded HTTP request reaches vLLM (resulting in slightly fewer actual hits than predicted).
- Conversely, `speculativeIndexing: true` predicts blocks that are currently in-flight to a pod before ZMQ confirmation arrives.
Thus, the exact `1,088.0 == 1,088.0` match in `T04` proves that the tokenization (`/v1/completions/render`), 64-token `xxh64` block chunking, ZMQ event ingestion, and vLLM block manager agree to the exact token on our CPU stack.

---

**Previous Chapter**: [**Chapter 07 — KV Cache Mechanics & Prefix-Cache-Aware Routing**](./07-kv-cache-and-prefix-caching.md)  
**Next Chapter**: [**Chapter 09 — Traffic Flow Control, Priority Bands, and Overload Shedding**](./09-flow-control-and-overload.md)
