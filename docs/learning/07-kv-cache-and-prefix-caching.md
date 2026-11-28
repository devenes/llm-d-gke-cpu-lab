# Chapter 07 — KV Cache Mechanics & Prefix-Cache-Aware Routing

This chapter explains how vLLM's block-level KV cache works, why prefix-cache locality across replicas is essential for low Time to First Token (TTFT), how **Approximate Prefix-Cache Routing (`T03`)** compares against **Precise Prefix-Cache Routing (`T04`)** and **Basic Kubernetes Service Round-Robin (`T11`)**, and when each routing strategy excels.

---

## 1. What a KV Cache Stores and Why It Avoids Repeated Computation

In causal Transformer models like `Qwen/Qwen2.5-0.5B-Instruct`, self-attention is **causal** (lower-triangular): the Key ($K_i$) and Value ($V_i$) vectors of token $t_i$ at position $i$ depend **only** on the tokens $t_1, t_2, \dots, t_i$ that precede it—never on future tokens $t_{i+1 \dots P}$.

Consequently, if two requests share an identical prefix of $C$ tokens (for example, a 1,000-token system prompt, RAG document context, or multi-turn conversation history):

$$\text{Request 1: } [\underbrace{t_1, t_2, \dots, t_{1000}}_{\text{Shared System Prefix}}, \underbrace{q_1, \dots, q_{50}}_{\text{User Query 1}}]$$

$$\text{Request 2: } [\underbrace{t_1, t_2, \dots, t_{1000}}_{\text{Shared System Prefix}}, \underbrace{u_1, \dots, u_{50}}_{\text{User Query 2}}]$$

the $K$ and $V$ tensors for tokens $t_1 \dots t_{1000}$ across all Transformer layers are **mathematically identical** between Request 1 and Request 2.

### Block-Level Prefix Caching in vLLM (`--block-size=64`)
In our deployment ([`patch-vllm.yaml`](../../deploy/model-server/overlays/experimental-small/patch-vllm.yaml)), vLLM runs with `--enable-prefix-caching --block-size=64`:
- Prompts are sliced into contiguous blocks of **64 tokens**.
- A 1,054-token prompt (as in [`T03`](../tests/T03-approximate-prefix-cache-routing.md)) consists of **16 full 64-token blocks** ($16 \times 64 = 1,024$ tokens) plus a trailing partial block of $30$ tokens.
- On a **Cold Request**, `vllm:prefix_cache_queries_total` increases by `1,054`, `vllm:prefix_cache_hits_total` increases by `0` (`0.0%` hit rate), and vLLM computes prefill across all `1,054` tokens while storing the 16 full blocks in its local RAM cache.
- On a **Warm Request** routed to that **same replica**, vLLM matches all 16 full blocks (`1,024` tokens) in RAM! It only computes prefill on the trailing `~30` uncached tokens, achieving a **`97.62%` warm-only cache hit rate** ($\frac{1024}{1049}$ tokens per warm request in `T03`) and cutting median TTFT from **`0.7956s` down to `0.6231s`** (`1.28x` speedup).

---

## 2. Why Cache Affinity Requires an Inference-Aware Router

Each vLLM replica (`Pod 1` and `Pod 2`) stores its KV cache in its own isolated container memory (`VLLM_CPU_KVCACHE_SPACE=4` GiB). There is no shared memory bus between Pods for cached attention blocks.

Consider what happens when a client sends 3 distinct system prefixes (`P0`, `P1`, `P2`) across 2 replicas (`Pod 0`, `Pod 1`) in rounds (our exact [`T11`](../tests/T11-cache-routing-ablation.md) workload):

```mermaid
flowchart TB
  subgraph Bad["Cache-Unaware L4 Round-Robin (T11 Arm 1: 48.41% Hit Rate)"]
    direction LR
    RR0["Round 0 (Cold):<br/>req 0 (P0) -> Pod 0 (Miss)<br/>req 1 (P1) -> Pod 1 (Miss)<br/>req 2 (P2) -> Pod 0 (Miss)"]
    RR1["Round 1 (Parity Flip!):<br/>req 3 (P0) -> Pod 1 (MISS! P0 is on Pod 0)<br/>req 4 (P1) -> Pod 0 (MISS! P1 is on Pod 1)<br/>req 5 (P2) -> Pod 1 (MISS! P2 is on Pod 0)"]
    RR0 --> RR1
  end

  subgraph Good["llm-d Prefix-Cache-Aware Routing (T11 Arms 2 & 3: ~72.6% Hit Rate)"]
    direction LR
    CA0["Round 0 (Cold):<br/>req 0 (P0) -> Pod 1 (Miss, Caches P0)<br/>req 1 (P1) -> Pod 0 (Miss, Caches P1)<br/>req 2 (P2) -> Pod 1 (Miss, Caches P2)"]
    CA1["Rounds 1, 2, 3 (Sticky Affinity!):<br/>All P0 reqs -> Pod 1 (HIT!)<br/>All P1 reqs -> Pod 0 (HIT!)<br/>All P2 reqs -> Pod 1 (HIT!)"]
    CA0 --> CA1
  end
```

Because the number of distinct prefixes (`3`) and the number of replicas (`2`) are coprime ($\gcd(3, 2) = 1$), a round-robin load balancer sends `Round 1` of every prefix to the **wrong** replica (`req 3` with `P0` lands on `Pod 1`, whereas `P0` was cached on `Pod 0` during `req 0`). This doubles the number of cold prefill computations from `3` to `6` and wastes half of each replica's KV cache storing duplicate copies of the same prefixes!

---

## 3. Approximate vs. Precise Prefix-Cache Routing in `llm-d`

`llm-d` provides two distinct mechanisms for the Endpoint Picker (`epp`) to track which replica holds which prefix blocks:

| Dimension | 1. Approximate Prefix-Cache Routing (`optimized-baseline`) | 2. Precise Prefix-Cache Routing (`precise-prefix-cache`) |
|---|---|---|
| **Helm Values File** | [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml) | [`deploy/llm-d/precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml) |
| **EPP Producer Plugin** | `approx-prefix-cache-producer` | `token-producer` + `precise-prefix-cache-producer` |
| **How Prompts Are Tokenized/Chunked** | EPP hashes incoming prompt strings/messages directly in Go memory without calling an external tokenizer. | EPP calls vLLM's HTTP `POST /v1/completions/render` endpoint to obtain exact model `token_ids` and hashes 64-token blocks with `xxh64`. |
| **How Replica Cache State Is Tracked** | **Heuristic routing history**: EPP remembers which pod it routed each prefix hash to within a sliding window. | **Real-time ZMQ KV events**: EPP subscribes to each vLLM Pod's ZMQ `PUB` socket (`port 5556`) and replay socket (`port 5559`), indexing exact `BlockStored` and `BlockRemoved` events. |
| **Extra Per-Request Network Hop?** | **None (`0` extra HTTP calls)** | **Yes (`1` HTTP `POST /v1/*/render` call per request)** |
| **Awareness of Cache Evictions?** | **No**: Cannot know if a vLLM replica evicted a block under memory pressure. | **Yes**: Immediately removes evicted blocks from `kvBlockIndex` when vLLM publishes `BlockRemoved`. |

---

## 4. Concrete Evidence from `T03`, `T04`, and `T11`

### 4.1 `T03`: Approximate Prefix-Cache Routing Across 4 Workload Phases
In [`T03`](../tests/T03-approximate-prefix-cache-routing.md) ([`audit-2026-10-22/T03-prefix-cache-routing.json`](../../artifacts/test-results/audit-2026-10-22/T03-prefix-cache-routing.json)), we separated cold, warm-only, combined, unshared, and alternating prefix phases:

| Phase in `T03` | Requests | Prefix Queries $\Delta$ (Tokens) | Prefix Hits $\Delta$ (Tokens) | Measured Hit Rate | Median TTFT (`p50`) | Pod Split (`87nlp` / `vc7ns`) |
|---|---|---|---|---|---|---|
| **Phase 1: Cold Seed (Prefix A)** | `1` | `1,054` | `0` | **`0.00%`** | `0.7956s` | `0 / 1` |
| **Phase 2: Warm Prefix A (Warm-Only)** | `8` | `8,392` | `8,192` | **`97.62%`** | **`0.6231s`** (`1.28x` faster) | `0 / 8` (`100%` sticky) |
| **Phase 2: Combined (Cold + Warm)** | `9` | `9,446` | `8,192` | **`86.72%`** | `0.6231s` | `0 / 9` |
| **Phase 3: 4 Distinct Unshared Prefixes** | `4` | `4,848` | `0` | **`0.00%`** | `1.0887s` | **`2 / 2`** (Load-balanced!) |
| **Phase 4: Alternating Prefix A & B** | `6` | `6,294` | `5,120` | **`81.35%`** | `0.6231s` | `0 / 6` |

Notice how **Phase 2** proves cache stickiness (`8/8` warm requests routed to `vc7ns` with `97.62%` hit rate), while **Phase 3** proves that when prompts do **not** share a cached prefix, `token-load-scorer` distributes them evenly (`2 / 2`) across both replicas.

### 4.2 `T04`: Precise Prefix-Cache Routing with Exact Block-Count Verification
In [`T04`](../tests/T04-precise-prefix-cache-routing.md) ([`audit-2026-10-22/T04-precise-prefix-cache.json`](../../artifacts/test-results/audit-2026-10-22/T04-precise-prefix-cache.json)), we sent 1 cold seed request (`t04-req-0`) followed by 5 warm requests (`t04-req-1..5`) sharing a `1,156`-token prompt (`17` shared 64-token prefix blocks = `1,088` tokens + `68` unique suffix tokens):
- On `t04-req-0` (cold): EPP recorded `+1.0` `/v1/completions/render` call, `+36.0` ZMQ KV block admissions, `0.0` block lookup hits, `0.0` predicted cached tokens, and `0.0` actual vLLM hits (`1.122s` latency).
- On **each** of `t04-req-1` through `t04-req-5` (warm): EPP recorded **`+1.0` render call**, **`+17.0` KV block index lookup hits**, and **`+1,088.0` EPP predicted cached tokens**, which matched vLLM's actual `vllm:prefix_cache_hits_total` delta of **`+1,088.0` tokens** (`17 * 64 = 1,088`) on every single request, reducing median latency to **`0.8993s`**.

### 4.3 `T11`: 3-Way Controlled Ablation (`12` Requests = `3` Prefixes $\times$ `4` Rounds)
In [`T11`](../tests/T11-cache-routing-ablation.md) ([`audit-2026-10-22/T11-cache-routing-ablation.json`](../../artifacts/test-results/audit-2026-10-22/T11-cache-routing-ablation.json) and [`gap-closure-2026-10-23/T11-cache-routing-ablation.json`](../../artifacts/test-results/gap-closure-2026-10-23/T11-cache-routing-ablation.json)):

| Routing Strategy (`T11`) | Queries $\Delta$ | Hits $\Delta$ | Overall Hit Rate | Warm TTFT `p50` (`audit` / `gap`) | Warm TTFT `p95` (`audit` / `gap`) | Wall Time (`audit` / `gap`) | Pod Split |
|---|---|---|---|---|---|---|---|
| **Arm 1: Basic K8s Service (L4 Round-Robin)** | `7,932` | `3,840` | **`48.41%`** | `0.6975s` / `0.6711s` | `1.0100s` / `1.0046s` | `18.335s` / `18.210s` | `6 / 6` |
| **Arm 2: `llm-d` Approximate Prefix-Cache** | `7,932` | `5,760` | **`72.62%`** | `0.6764s` / `0.6733s` | **`0.6947s` / `0.7438s`** | **`15.734s` / `14.689s`** | `8 / 4` (`4 / 8`) |
| **Arm 3: `llm-d` Precise Prefix-Cache** | `7,944` | `5,760` | **`72.51%`** | **`0.6758s` / `0.6645s`** | **`0.6831s` / `0.6760s`** | `16.453s` / `15.804s` | `4 / 8` |

### 4.4 When Does Precise Beat Approximate? (Crucial Interpretation Caveat)
Look closely at Arms 2 and 3 in the table above:
- Both `llm-d` strategies achieved **`5,760` cached token hits** (`+50%` more hits than the `3,840` hits of L4 round-robin) and reduced warm `p95` TTFT by **`~31–32%`**.
- However, in this 12-request study, **Approximate routing finished in slightly less total wall time (`15.734s` vs. `16.453s`)** because it did not have to make 12 synchronous HTTP calls to `/v1/completions/render`.
- **Why?** Because `3` prefixes of `~660` tokens (`~2,000` tokens total) consume less than `1%` of each replica's `4 GiB` KV cache (`VLLM_CPU_KVCACHE_SPACE=4`), **zero KV blocks were ever evicted during `T11`**. When no blocks are evicted, heuristic routing history and real-time ZMQ block indexing agree 100% on which pod holds which prefix.
- **When Precise Routing Provides Additional Value**: Precise routing is specifically designed for **memory-constrained, high-churn environments** where active KV caches constantly evict older blocks (`BlockRemoved` ZMQ events), or where multiple router instances start cold and need to learn existing replica cache contents via ZMQ replay (`port 5559`).

---

**Previous Chapter**: [**Chapter 06 — vLLM CPU Inference on Intel Sapphire Rapids (AMX)**](./06-vllm-cpu-inference.md)  
**Next Chapter**: [**Chapter 08 — ZMQ KV Events, `/v1/*/render`, and Precise Prefix-Cache Routing**](./08-zmq-kv-events-and-precise-routing.md)
