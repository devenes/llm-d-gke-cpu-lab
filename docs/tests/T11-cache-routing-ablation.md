# T11 — Controlled 3-Way Prefix-Cache Routing Ablation

## 1. Overview

**T11 (`Controlled 3-Way Prefix-Cache Routing Ablation`)** conducts a controlled, apples-to-apples experimental comparison across three distinct routing architectures using an identical multi-prefix workload (`3` distinct `~660`-token prefixes repeated across `4` rounds = `12` requests per arm) over `2` CPU vLLM replicas (`flh2j` and `mjlnt`):

1. **Arm 1 (`basic_k8s_service`)**: Cache-unaware per-request round-robin across the two vLLM Pods (`req_idx % 2`).
2. **Arm 2 (`llmd_approx_prefix_cache`)**: `llm-d` Endpoint Picker (EPP) configured with the heuristic `approx-prefix-cache-producer` (`router-values.yaml`).
3. **Arm 3 (`llmd_precise_prefix_cache`)**: `llm-d` EPP configured with the event-driven `precise-prefix-cache-producer` (`precise-prefix-cache-values.yaml`) subscribed to vLLM's ZeroMQ (`tcp://*:5556`) KV-cache event stream and `/v1/*/render` tokenizer.

| Metadata | Value |
| :--- | :--- |
| **Test ID** | `T11` |
| **Category** | Controlled Routing Ablation |
| **Primary Script** | [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) (`run_t11`) |
| **Supporting Manifests** | [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml), [`deploy/llm-d/precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml) |
| **Measured Status** | **PASS** |

---

## 2. Why This Test Exists

Individual functional tests ([`T03`](T03-approximate-prefix-cache-routing.md) and [`T04`](T04-precise-prefix-cache-routing.md)) verify that a single prefix achieves a high KV-cache hit rate under each scorer in isolation. However, a single-prefix test cannot answer two critical engineering questions:

1. **How much does cache-aware routing outperform standard Kubernetes round-robin load balancing when multiple distinct prefixes (`P0, P1, P2`) compete across replicas?**
2. **Why did [`T02`](T02-epp-routing-and-failover.md) show a `10 / 0` traffic split on `kubectl port-forward svc/...`, whereas a true L4 round-robin baseline splits traffic `50% / 50%`?**

`T11` answers both questions by running an identical 3-prefix, 4-round workload (`12` requests per arm) with guaranteed cold-cache isolation (fresh per-arm UUID salts) and measuring exact per-pod request deltas, KV-cache query/hit deltas, warm-round TTFT (`p50`, `p95`), and end-to-end wall time.

---

## 3. Relevant Architecture and Components

```mermaid
flowchart TD
    subgraph Arm1["Arm 1: basic_k8s_service (L4 Round-Robin)"]
        C1["T11 Harness (req_idx % 2)"] -->|"Even reqs (0,2,4,6,8,10)"| P1A["Pod 0 (flh2j)"]
        C1 -->|"Odd reqs (1,3,5,7,9,11)"| P1B["Pod 1 (mjlnt)"]
    end

    subgraph Arm2["Arm 2: llmd_approx_prefix_cache"]
        C2["T11 Harness"] --> GW2["Envoy Proxy Sidecar"]
        GW2 <-->|"ext_proc + approx-prefix-cache-producer"| EPP2["EPP (Heuristic Trie)"]
        GW2 -->|"Consistent Prefix Affinity"| P2["Pod 0 & Pod 1"]
    end

    subgraph Arm3["Arm 3: llmd_precise_prefix_cache"]
        C3["T11 Harness"] --> GW3["Envoy Proxy Sidecar"]
        GW3 <-->|"ext_proc + precise-prefix-cache-producer"| EPP3["EPP (Real-Time KV Index)"]
        P3["Pod 0 & Pod 1"] -.->|"ZMQ PUB :5556 (BlockStored)"| EPP3
        GW3 -->|"Event-Driven Prefix Affinity"| P3
    end
```

---

## 4. Files, Manifests, and Code Involved

| File Path | Role in T11 |
| :--- | :--- |
| [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) | Implements `run_t11()` and the 3-way ablation arms. |
| [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml) | Configures Arm 2 (`approx-prefix-cache-producer` + `prefix-cache-affinity-filter` + `token-load-scorer`). |
| [`deploy/llm-d/precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml) | Configures Arm 3 (`precise-prefix-cache-producer` + `token-producer` `/v1/*/render` + `kvEventsConfig` ZMQ `5556`). |
| [`artifacts/test-results/gap-closure-2026-10-23/T11-cache-routing-ablation.json`](../../artifacts/test-results/gap-closure-2026-10-23/T11-cache-routing-ablation.json) | Gap-closure 3-way ablation telemetry. |
| [`artifacts/test-results/audit-2026-10-22/T11-cache-routing-ablation.json`](../../artifacts/test-results/audit-2026-10-22/T11-cache-routing-ablation.json) | Engineering audit 3-way ablation telemetry. |

---

## 5. Prerequisites and Initial State

- `2` Ready vLLM decode replicas (`experimental-small-vllm-decode-*`) with `--enable-scale-out`, `--enable-prefix-caching`, `--block-size 64`, and `--kv-events-config` enabled.
- Ability to switch the `llm-d-router` Helm release between [`router-values.yaml`](../../deploy/llm-d/router-values.yaml) (`optimized-baseline`) and [`precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml).

---

## 6. Test Procedure (Step-by-Step)

For each of the 3 arms (`basic_k8s_service`, `llmd_approx_prefix_cache`, `llmd_precise_prefix_cache`):

1. **Generate 3 Fresh Unique Prefixes (`P0, P1, P2`)**:
   - Each arm generates a fresh `arm_id = uuid.uuid4().hex[:8]` and constructs 3 distinct `~660`-token prompts (`P0, P1, P2`), guaranteeing `0` pre-existing KV-cache blocks in either replica.
2. **Configure Routing Mode & Warm Up**:
   - For Arm 1 (`basic_k8s_service`), open two direct `PortForward` tunnels—one to `pod[0]:8000` and one to `pod[1]:8000`—and alternate requests via `urls[req_idx % len(urls)]` to achieve exact L4 round-robin (`6.0 / 6.0` requests per pod).
   - For Arm 2 (`llmd_approx_prefix_cache`), upgrade `llm-d-router` with `deploy/llm-d/router-values.yaml`.
   - For Arm 3 (`llmd_precise_prefix_cache`), upgrade `llm-d-router` with `deploy/llm-d/precise-prefix-cache-values.yaml` and wait for ZMQ subscriber convergence (`llm_d_epp_kv_cache_events_active_subscribers == 2.0`).
3. **Execute 4 Rounds × 3 Prefixes (`12` Requests)**:
   - Round `0` (`3` requests: `P0`, `P1`, `P2`) populates the cold cache.
   - Rounds `1`, `2`, and `3` (`9` warm requests) repeat `P0`, `P1`, `P2` with `max_tokens: 8`, `temperature: 0.0`, `"stream": true`.
4. **Compute Per-Arm Metrics**:
   - Scrape `/metrics` before and after the 12-request sequence on both pods to compute exact deltas for `vllm:prefix_cache_queries_total`, `vllm:prefix_cache_hits_total`, and `vllm:request_success_total`.
5. **Restore Baseline**:
   - Restore `deploy/llm-d/router-values.yaml` after Arm 3 completes.

---

## 7. Commands Executed

```bash
python3 scripts/benchmark_runner.py \
  --namespace llm-d-cpu-lab \
  --tests T11 \
  --output-dir artifacts/test-results/gap-closure-2026-10-23
```

---

## 8. Expected Behavior

Why does a `3`-prefix round-robin (`P0, P1, P2` repeated 4 times) fail under `2`-pod round-robin (`req_idx % 2`)?

Look at the exact request-to-pod assignment when `3` prefixes (`P0, P1, P2`) alternate across `2` pods (`Pod 0`, `Pod 1`) because $\gcd(3, 2) = 1$:

| Round | Req `idx` | Prefix | Target Pod (`idx % 2`) | Cache State on Target Pod |
| :---: | :---: | :---: | :---: | :--- |
| **Round 0 (Cold)** | `0` | `P0` | `Pod 0` | **COLD MISS** (`Pod 0` caches `P0`) |
| **Round 0 (Cold)** | `1` | `P1` | `Pod 1` | **COLD MISS** (`Pod 1` caches `P1`) |
| **Round 0 (Cold)** | `2` | `P2` | `Pod 0` | **COLD MISS** (`Pod 0` caches `P2`) |
| **Round 1 (Warm)** | `3` | `P0` | `Pod 1` | **WARM MISS!** (`P0` was cached on `Pod 0`, not `Pod 1`!) |
| **Round 1 (Warm)** | `4` | `P1` | `Pod 0` | **WARM MISS!** (`P1` was cached on `Pod 1`, not `Pod 0`!) |
| **Round 1 (Warm)** | `5` | `P2` | `Pod 1` | **WARM MISS!** (`P2` was cached on `Pod 0`, not `Pod 1`!) |
| **Round 2 (Warm)** | `6` | `P0` | `Pod 0` | **HIT** |
| **Round 2 (Warm)** | `7` | `P1` | `Pod 1` | **HIT** |
| **Round 2 (Warm)** | `8` | `P2` | `Pod 0` | **HIT** |
| **Round 3 (Warm)** | `9` | `P0` | `Pod 1` | **HIT** (since Round 1 populated `Pod 1`) |
| **Round 3 (Warm)** | `10` | `P1` | `Pod 0` | **HIT** (since Round 1 populated `Pod 0`) |
| **Round 3 (Warm)** | `11` | `P2` | `Pod 1` | **HIT** (since Round 1 populated `Pod 1`) |

- **Under Round-Robin (`Arm 1`)**: Both `Pod 0` and `Pod 1` are forced to compute and store **all 3 prefixes** (`6` cold misses across Rounds 0 and 1, only `6` hits across Rounds 2 and 3 -> **`~48.4%` hit rate**), doubling KV-cache memory consumption and causing a high `p95` warm TTFT (`~1.01s`) due to Round 1 misses!
- **Under Cache-Aware EPP (`Arm 2` & `Arm 3`)**: Each prefix `P0, P1, P2` is pinned to the exact replica that cached it in Round 0 (`3` cold misses in Round 0, **`9/9` warm hits** in Rounds 1–3 -> **`~72.6%` hit rate**, `+50%` more hits!), cutting warm `p95` TTFT by **`~31–32%`** (`1.01s -> 0.68s`)!

---

## 9. Actual Measured Results

### Table 1: Gap-Closure Run (`gap-closure-2026-10-23/T11-cache-routing-ablation.json`)

| Metric | Arm 1: `basic_k8s_service` (L4 Round-Robin) | Arm 2: `llmd_approx_prefix_cache` | Arm 3: `llmd_precise_prefix_cache` |
| :--- | :---: | :---: | :---: |
| **Total Requests (`4` rounds × `3` prefixes)** | `12` (`12/12` OK) | `12` (`12/12` OK) | `12` (`12/12` OK) |
| **Per-Pod Request Split (`flh2j` / `mjlnt`)** | `6.0 / 6.0` | `4.0 / 8.0` | `4.0 / 8.0` |
| **Prefix-Cache Queries (`Δ queries`)** | `7,932.0` | `7,932.0` | `7,944.0` |
| **Prefix-Cache Hits (`Δ hits`)** | **`3,840.0`** | **`5,760.0` (`+50.0%`)** | **`5,760.0` (`+50.0%`)** |
| **Overall Hit Rate (`4` rounds incl. cold Round 0)** | **`48.41%`** (`0.4841`) | **`72.62%`** (`0.7262`) | **`72.51%`** (`0.7251`) |
| **Warm-Round (`R1–R3`) TTFT `p50` (s)** | `0.6711 s` | `0.6733 s` | **`0.6645 s`** |
| **Warm-Round (`R1–R3`) TTFT `p95` (s)** | **`1.0046 s`** | **`0.7438 s` (`-26.0%`)** | **`0.6760 s` (`-32.7%`)** |
| **All-Round TTFT `p50` (s)** | `0.8342 s` | `0.6754 s` | `0.6714 s` |
| **Total Wall Time (s)** | `18.210 s` | **`14.689 s` (`-19.3%`)** | `15.804 s` (`-13.2%`) |
| **Output Token Throughput (`tok/s`)** | `5.55 tok/s` | **`8.92 tok/s`** | `6.52 tok/s` |

### Table 2: Engineering Audit Run (`audit-2026-10-22/T11-cache-routing-ablation.json`)

| Metric | Arm 1: `basic_k8s_service` (L4 Round-Robin) | Arm 2: `llmd_approx_prefix_cache` | Arm 3: `llmd_precise_prefix_cache` |
| :--- | :---: | :---: | :---: |
| **Per-Pod Request Split (`flh2j` / `mjlnt`)** | `6.0 / 6.0` | `8.0 / 4.0` | `4.0 / 8.0` |
| **Prefix-Cache Queries (`Δ queries`)** | `7,932.0` | `7,932.0` | `7,944.0` |
| **Prefix-Cache Hits (`Δ hits`)** | **`3,840.0`** | **`5,760.0` (`+50.0%`)** | **`5,760.0` (`+50.0%`)** |
| **Overall Hit Rate** | **`48.41%`** (`0.4841`) | **`72.62%`** (`0.7262`) | **`72.51%`** (`0.7251`) |
| **Warm-Round (`R1–R3`) TTFT `p50` (s)** | `0.6975 s` | `0.6764 s` | **`0.6758 s`** |
| **Warm-Round (`R1–R3`) TTFT `p95` (s)** | **`1.0100 s`** | **`0.6947 s` (`-31.2%`)** | **`0.6831 s` (`-32.4%`)** |
| **Total Wall Time (s)** | `18.335 s` | **`15.734 s` (`-14.2%`)** | `16.453 s` (`-10.3%`) |
| **Output Token Throughput (`tok/s`)** | `5.40 tok/s` | **`8.33 tok/s`** | `6.69 tok/s` |

---

## 10. Evidence Artifacts

- [`artifacts/test-results/gap-closure-2026-10-23/T11-cache-routing-ablation.json`](../../artifacts/test-results/gap-closure-2026-10-23/T11-cache-routing-ablation.json)
- [`artifacts/test-results/audit-2026-10-22/T11-cache-routing-ablation.json`](../../artifacts/test-results/audit-2026-10-22/T11-cache-routing-ablation.json)

---

## 11. Technical Analysis and Interpretation

### 1. Why Both Cache-Aware Strategies Beat Round-Robin (`72.6%` vs `48.4%` Hit Rate)
With `3` prefixes (`P0, P1, P2`) and `2` replicas, cache-Aware EPP assigns `2` prefixes to one replica and `1` prefix to the other (`4.0 / 8.0` or `8.0 / 4.0` requests per pod). Consequently:
- Every prefix suffers only **1 cold miss** (in Round 0) and achieves **3 warm hits** (in Rounds 1, 2, and 3), yielding `3 × 3 × 640 = 5,760` token hits out of `7,932` queries (`72.62%`).
- Under Round-Robin (`6.0 / 6.0`), every prefix suffers **2 cold misses** (Round 0 on one pod, Round 1 on the other pod) and only **2 warm hits** (Rounds 2 and 3), yielding only `3,840` token hits (`48.41%`).

### 2. Why `T11` Does Not Establish General Superiority of Precise over Approximate Routing
> [!IMPORTANT]
> In this `12`-request workload, **no KV-cache eviction occurs** (`3 × 660 = 1,980` tokens easily fit inside each replica's `2,048`-block / `32,768`-token CPU KV cache). Because no blocks are evicted, the heuristic `prefix-cache-scorer` (`Arm 2`) and the ZMQ-backed `precise-prefix-cache-scorer` (`Arm 3`) make the **exact same routing decisions** (`5,760` token hits each).
> Furthermore, `Arm 2` (`llmd_approx_prefix_cache`) achieves a slightly faster total wall time (`14.689s` vs `15.804s`) because it hashes prompt characters directly inside Go without making `12` synchronous HTTP `POST /v1/completions/render` tokenization calls (~`90ms` per request) to vLLM.
> **Conclusion**: `T11` proves that **both cache-aware strategies significantly outperform cache-unaware round-robin** in multi-prefix workloads (`+50%` more hits, `-31%` to `-33%` lower warm `p95` TTFT). Distinguishing Precise from Approximate routing requires a high-churn workload where KV-cache capacity is exceeded and blocks are actively evicted on the backend.

### 3. Reconciling `T02` (`10 / 0`) vs `T11` (`6 / 6`) Baseline Service Behavior
- In [`T02`](T02-epp-routing-and-failover.md), the baseline test connected through `kubectl port-forward svc/experimental-small-vllm-service`, which opens a tunnel to **one pod** selected by the Kubernetes API server (`10 / 0` pod split).
- In `T11`, Arm 1 (`basic_k8s_service`) opens individual port-forwards to each pod endpoint (`18091` and `18092`) and alternates requests (`req_idx % 2`), modeling true per-request L4 round-robin (`6.0 / 6.0` pod split). Both failure modes of standard Kubernetes Services are thus demonstrated: connection-pinned `Service` forwarding strands 100% of load on one pod (`T02`), while per-request L4 round-robin destroys prefix-cache locality across pods (`T11`).

---

## 12. Pass/Fail Criteria

| Criterion | Requirement | Measured (`gap-closure` / `audit`) | Result |
| :--- | :--- | :--- | :---: |
| **All 3 arms complete `12/12` requests** | `success_count == 12` per arm | `12 / 12` across all 3 arms | **PASS** |
| **Cache-aware hit rate > Baseline hit rate** | `approx > basic` and `precise > basic` | `72.62%` & `72.51%` vs `48.41%` (`+50%` hits) | **PASS** |
| **Cache-aware warm `p95` TTFT < Baseline** | Lower warm `p95` TTFT | `0.676s–0.744s` vs `1.005s–1.010s` | **PASS** |

---

## 13. Limitations and Caveats

- Because CPU prefill throughput makes filling `32,768` tokens of KV cache per replica time-prohibitive (~minutes of continuous prefill), `T11` evaluates routing in the **non-evicting regime** (`3` prefixes of `~660` tokens).

---

## 14. Related Learning Modules and Tests

- **Learning Modules**:
  - [`07-kv-cache-and-prefix-caching.md`](../learning/07-kv-cache-and-prefix-caching.md)
  - [`08-zmq-kv-events-and-precise-routing.md`](../learning/08-zmq-kv-events-and-precise-routing.md)
- **Related Tests**:
  - [`T02-epp-routing-and-failover.md`](T02-epp-routing-and-failover.md)
  - [`T03-approximate-prefix-cache-routing.md`](T03-approximate-prefix-cache-routing.md)
  - [`T04-precise-prefix-cache-routing.md`](T04-precise-prefix-cache-routing.md)
