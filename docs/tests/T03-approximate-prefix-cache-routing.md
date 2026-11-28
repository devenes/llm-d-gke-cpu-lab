# `T03` — Approximate Prefix-Cache-Aware Routing

## 1. Purpose and Learning Objectives
`T03` evaluates `llm-d`'s default **Approximate Prefix-Cache Routing** (`approx-prefix-cache-producer` + `prefix-cache-affinity-filter` in `optimized-baseline` mode). Its learning objectives are to:
1. Measure the exact prefix-cache hit rate and Time to First Token (TTFT) difference between a **Cold Seed Request (Phase 1)** and **Warm Follow-up Requests (Phase 2)** sharing a `~1,024`-token system prefix.
2. Explicitly separate the **Warm-Only Hit Rate (`97.62%`)** from the **Combined Cold+Warm Hit Rate (`86.72%`)** so cold-seed misses do not obscure steady-state cache reuse.
3. Verify that **Distinct Unshared Prefixes (Phase 3)** result in a `0.0%` hit rate and are load-balanced evenly (`2 / 2`) across both vLLM Pods.
4. Verify that **Alternating Shared Prefixes A & B (Phase 4)** maintain high prefix-cache hit rates (`81.35%`) and low TTFT (`0.6231s`).

## 2. Hypothesis / Question Investigated
- **Question**: Can `llm-d`'s in-memory `approx-prefix-cache-producer` accurately steer requests sharing a long prompt prefix to the specific vLLM CPU replica that cached that prefix, achieving `> 95%` warm token reuse and measurable TTFT speedup on CPU—while still load-balancing unshared prompts across replicas?

## 3. Relevant Infrastructure and Components
- **Router Configuration**: [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml) (`approx-prefix-cache-producer`, `inflight-load-producer`, `prefix-cache-affinity-filter` with `peakPrefillThroughput: 350`, `token-load-scorer`)
- **Model-Server Replicas (`2`)**: `experimental-small-vllm-decode` Pods (`87nlp` and `vc7ns` in `audit-2026-10-22`; `flh2j` and `mjlnt` in `repro-2026-10-22`) running with `--enable-prefix-caching --block-size=64`
- **Runner Function**: `run_t03()` in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py)

## 4. Test Setup and Important Configuration
- To prevent prior test runs from pre-populating the prefix cache, `run_t03()` generates a **fresh UUID-salted `~1,024`-token prefix (`Prefix A`)** on every execution (`run_uid = uuid.uuid4().hex[:10]`).
- In Phase 3, `run_t03()` generates `4` completely distinct UUID-salted `~1,212`-token prompts (`Unshared #0`..`#3`).
- In Phase 4, `run_t03()` generates a second fresh shared prefix (`Prefix B`) and alternates `Prefix A, Prefix B, Prefix A, Prefix B, Prefix A, Prefix B` across `6` requests.

## 5. Step-by-Step Explanation of What the Test Runner Does
1. **Phase 1 — Cold Seed (`Prefix A`, `1` Request)**:
   - Scrapes `vllm:prefix_cache_queries_total`, `vllm:prefix_cache_hits_total`, and `vllm:request_success_total` on both vLLM Pods (`s0`).
   - Sends `1` streaming request with `Prefix A` (`1,054` prompt tokens) through `svc/llm-d-router-epp:80`.
   - Scrapes both Pods (`s1`) and verifies `hits_delta == 0.0` (`0.0%` cold hit rate) and records which Pod (`vc7ns`) received and cached `Prefix A`.
2. **Phase 2 — Warm Requests (`Prefix A`, `8` Requests)**:
   - Sends `8` sequential streaming requests with the same `Prefix A` and distinct short user questions (`Question #1`..`#8`).
   - Scrapes both Pods (`s2`) and computes both:
     - **Warm-Only metrics** (`s2 - s1`): across the `8` warm requests alone.
     - **Combined Cold+Warm metrics** (`s2 - s0`): across all `9` (`1 + 8`) requests.
3. **Phase 3 — Distinct Unshared Prefixes (`4` Requests)**:
   - Sends `4` requests, each with a completely unique `~1,212`-token prompt.
   - Scrapes both Pods (`s3`) to verify `0.0%` hit rate (`s3 - s2`) and checks per-pod request distribution (`2.0 / 2.0`).
4. **Phase 4 — Alternating Shared Prefixes (`Prefix A` & `Prefix B`, `6` Requests)**:
   - Sends `6` requests alternating between `Prefix A` (already warm from Phase 2) and a new `Prefix B` (cold on its first appearance, warm on its 2nd and 3rd appearances).
   - Scrapes both Pods (`s4`) and computes the phase hit rate (`s4 - s3`).

## 6. Observed Results (From Stored Evidence Artifacts)
From [`artifacts/test-results/audit-2026-10-22/T03-prefix-cache-routing.json`](../../artifacts/test-results/audit-2026-10-22/T03-prefix-cache-routing.json) (and verified in [`repro-2026-10-22/T03-prefix-cache-routing.json`](../../artifacts/test-results/repro-2026-10-22/T03-prefix-cache-routing.json)):

| Phase | Requests | Queries $\Delta$ (Tokens) | Hits $\Delta$ (Tokens) | Prefix Cache Hit Rate | Median TTFT `p50` (s) | Replica Split (`87nlp` / `vc7ns`) |
|---|---|---|---|---|---|---|
| **Phase 1: Cold Seed (`Prefix A`)** | `1` | `1,054.0` | `0.0` | **`0.00%`** | `0.7956s` | `0.0 / 1.0` |
| **Phase 2: Warm `Prefix A` (Warm-Only)** | `8` | `8,392.0` | `8,192.0` | **`97.62%`** | **`0.6231s`** (`p95: 0.6686s`, **`1.28x` speedup**) | **`0.0 / 8.0`** (`100%` sticky to `vc7ns`) |
| **Phase 2: Combined (Cold + Warm)** | `9` | `9,446.0` | `8,192.0` | **`86.72%`** | `0.6231s` | `0.0 / 9.0` |
| **Phase 3: Distinct Unshared Prefixes** | `4` | `4,848.0` | `0.0` | **`0.00%`** | `1.0887s` | **`2.0 / 2.0`** (`2,425` / `2,423` queries) |
| **Phase 4: Alternating `Prefix A` & `B`** | `6` | `6,294.0` | `5,120.0` | **`81.35%`** | `0.6231s` | `0.0 / 6.0` |

Cross-run comparison with `repro-2026-10-22` and `gap-closure-2026-10-23`:
- In `repro-2026-10-22/T03-prefix-cache-routing.json`: Cold TTFT = `0.9715s`, Warm-Only TTFT `p50` = `0.6290s` (**`1.54x` speedup**), Warm-Only Hit Rate = **`97.62%`** (`8,192 / 8,392`), Combined Hit Rate = **`86.72%`**.
- In `gap-closure-2026-10-23/repro-subset-T00-T04/T03-prefix-cache-routing.json`: Cold TTFT = `0.8190s`, Warm-Only TTFT `p50` = `0.6213s` (**`1.32x` speedup**), Warm-Only Hit Rate = **`97.62%`**, Combined Hit Rate = **`86.72%`**.

## 7. Metric Definitions & How to Interpret Results
- **Why Warm-Only Hit Rate Is Exactly `97.62%` (`8,192 / 8,392`)**:
  - Each of the 8 warm requests has $\frac{8392}{8} = 1,049$ prompt tokens.
  - The shared prefix spans **16 full 64-token blocks** ($16 \times 64 = 1,024$ tokens). The remaining $1,049 - 1,024 = 25$ tokens contain the unique per-request question suffix (`Question #i`).
  - Because `8/8` warm requests were routed by EPP to the exact replica (`vc7ns`) that cached `Prefix A` in Phase 1, all 8 requests hit all 16 cached blocks ($8 \times 1,024 = 8,192$ tokens), yielding $\frac{8192}{8392} = \mathbf{97.6168\%}$ (`97.62%`)—the **100% theoretical maximum** for 64-token block caching on that prompt!
- **Why Combined Cold+Warm Hit Rate Is `86.72%` (`8,192 / 9,446`)**:
  - Including the 1st cold request (`1,054` queries, `0` hits) adds `1,054` to the denominator: $\frac{8192}{8392 + 1054} = \frac{8192}{9446} = \mathbf{86.7245\%}$. Reporting both metrics prevents cold-seed dilution from hiding the `97.62%` warm accuracy.

## 8. What the Evidence Proves
- `approx-prefix-cache-producer` + `prefix-cache-affinity-filter` achieves **100% sticky routing (`8/8`)** to the cached replica for warm prefixes, yielding **`97.62%` warm token cache hits** and a **`1.28x`–`1.54x` TTFT speedup** on CPU.
- When requests have distinct unshared prefixes (Phase 3), EPP does not falsely pin them to one replica; it balances them evenly (`2.0 / 2.0`) across the pool.

## 9. What the Evidence Does Not Prove
- `T03` does not test behavior under KV-cache block eviction pressure (where `approx-prefix-cache-producer` has no ZMQ feedback from vLLM).
- `T03` does not compare `llm-d` against a baseline Kubernetes Service on the exact same workload (which is performed in `T11`).

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- Because `Prefix A` (`~1,024` tokens) is generated with a fresh UUID on each run, Phase 1 is guaranteed to be a genuine cold miss (`0.0%` hit rate).
- In Phase 4 (`Alternating Prefixes A & B`), all 6 requests routed to `vc7ns` because `vc7ns` was idle between sequential requests (`concurrency=1`); under sequential arrival with `0` in-flight queue backlog, routing `Prefix B`'s cold seed to `vc7ns` is valid and allows `vc7ns` to cache both `A` and `B`.

## 11. Exact Historical Evidence Paths
- Primary Audited Run: [`artifacts/test-results/audit-2026-10-22/T03-prefix-cache-routing.json`](../../artifacts/test-results/audit-2026-10-22/T03-prefix-cache-routing.json)
- Clean Subset Reproducibility Run 1: [`artifacts/test-results/repro-2026-10-22/T03-prefix-cache-routing.json`](../../artifacts/test-results/repro-2026-10-22/T03-prefix-cache-routing.json)
- Gap-Closure Subset Repro Run: [`artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T03-prefix-cache-routing.json`](../../artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T03-prefix-cache-routing.json)
- Initial Baseline Run: [`artifacts/test-results/T03-prefix-cache-routing.json`](../../artifacts/test-results/T03-prefix-cache-routing.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
python3 scripts/benchmark_runner.py --tests T03 --output-dir artifacts/test-results/manual-recheck
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires `2` Ready vLLM Pods (`--enable-prefix-caching --block-size=64`) and `llm-d-router-epp` in `optimized-baseline` mode.
- **Safety & Cluster Impact**: Non-disruptive; sends 19 sequential completion requests across 4 phases.

## 14. Concise Conclusion
`T03` passed across all runs, demonstrating that `llm-d` Approximate Prefix-Cache Routing achieves `97.62%` warm-only token cache hit rate (`100%` block-level accuracy) and `1.28x`–`1.54x` TTFT speedup while load-balancing unshared prompts `2 / 2`.

---

**Previous Test**: [**`T02 — EPP Routing & Failover`**](./T02-epp-routing-and-failover.md) | **Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T04 — Precise Prefix-Cache Routing`**](./T04-precise-prefix-cache-routing.md)
