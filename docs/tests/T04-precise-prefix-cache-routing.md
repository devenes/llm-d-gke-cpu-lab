# `T04` — Precise Prefix-Cache Routing (Correlated ZMQ KV Events & `/v1/*/render`)

## 1. Purpose and Learning Objectives
`T04` verifies that **Precise Prefix-Cache Routing** ([`deploy/llm-d/precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml)) works end-to-end on CPU-only vLLM replicas without GPUs. Specifically, it demonstrates:
1. Direct functionality of vLLM's `--enable-scale-out` tokenization endpoint (`POST /v1/completions/render`) on both CPU replicas.
2. Active ZeroMQ (`ZMQ`) KV-event subscription from `llm-d-router-epp` to both vLLM Pods on `tcp://<POD_IP>:5556` (`llm_d_epp_kv_cache_events_active_subscribers == 2.0`).
3. **Request-level correlation** across 1 cold seed request (`t04-req-0`) and 5 warm requests (`t04-req-1`..`t04-req-5`), proving that on every warm request:
   - EPP invokes `/v1/completions/render` (`+1.0`),
   - EPP receives ZMQ KV event updates (`+1.0`),
   - EPP matches exact 64-token `xxh64` blocks in `kvBlockIndex` (`+17.0` block hits), and
   - EPP's predicted cached token count (`+1,088.0` tokens) equals vLLM's actual prefix-cache hit count (`+1,088.0` tokens) on the selected Pod.

## 2. Hypothesis / Question Investigated
- **Question**: Can `llm-d`'s `precise-prefix-cache-producer` and `token-producer` plugins combine HTTP `/v1/completions/render` tokenization with ZMQ `BlockStored` KV events (`port 5556`) on CPU to predict the exact number of cached tokens (`17 blocks * 64 = 1,088 tokens`) before forwarding each request?

## 3. Relevant Infrastructure and Components
- **Router Configuration**: [`deploy/llm-d/precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml)
  - `token-producer`: Calls `vllm` `/v1/completions/render` and `/v1/chat/completions/render` (`messagesRenderMode: auto`).
  - `endpoint-notification-source`: Watches vLLM Pod IPs in `llm-d-cpu-lab`.
  - `precise-prefix-cache-producer`: `blockSizeTokens: 64`, `hashAlgorithm: xxh64`, `speculativeIndexing: true`, `kvBlockIndexConfig.enableMetrics: true`, `kvEventsConfig` (`engineType: "vllm"`, `topicFilter: "kv@"`, `discoverPods: true`, `socketPort: 5556`, `replaySocketPort: 5559`).
- **vLLM Configuration**: [`deploy/model-server/overlays/experimental-small/patch-vllm.yaml`](../../deploy/model-server/overlays/experimental-small/patch-vllm.yaml) (`--enable-scale-out`, `--block-size=64`, `--kv-events-config '{"enable_kv_cache_events":true,"publisher":"zmq","endpoint":"tcp://*:5556","replay_endpoint":"tcp://*:5559","topic":"kv@$(POD_IP):$(POD_PORT)@Qwen/Qwen2.5-0.5B-Instruct"}'`).

## 4. Test Setup and Important Configuration
- `run_t04()` upgrades the `llm-d-router` Helm release to `precise-prefix-cache-values.yaml` (plus `experimental-small-router.values.yaml`) and waits for `Deployment/llm-d-router-epp` rollout completion and ZMQ subscriber establishment.
- Generates a fresh UUID-salted `1,156`-token prompt where the first `1,088` tokens (`17` blocks of `64` tokens) are shared across all `6` requests (`t04-req-0` through `t04-req-5`), and the trailing `68` tokens contain the request-specific suffix.

## 5. Step-by-Step Explanation of What the Test Runner Does
In `run_t04()` ([`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py)):
1. **Direct Pod `/v1/completions/render` Verification**:
   - Port-forwards directly to each vLLM Pod (`pods[0]` and `pods[1]`) on `:8000` and sends `POST /v1/completions/render` with `"prompt": "Verify deterministic CPU render tokenization."`.
   - Verifies both Pods return `HTTP 200` and a valid 6-element `token_ids` array (`[68833, 1064, 9252, 6500, 3141, 1779]`).
2. **Router Switch to `precise-prefix-cache`**:
   - Runs `switch_router_mode(namespace, profile, "precise-prefix-cache", release_name)` and waits `6s` for EPP's ZMQ `SUB` sockets to connect to both Pods (`llm_d_epp_kv_cache_events_active_subscribers >= 2.0`).
3. **Per-Request Correlated Trace (`t04-req-0` .. `t04-req-5`)**:
   - Scrapes baseline EPP (`:9090/metrics`) and vLLM (`:8000/metrics`) counters (`epp_prev`, `vllm_prev`).
   - Loops through `i = 0..5`:
     - Sends request `t04-req-{i}-{uid}` with header `x-request-id: t04-req-{i}-{uid}` to `svc/llm-d-router-epp:80/v1/completions`.
     - Waits `0.8s` for asynchronous ZMQ `BlockStored` messages to flush to EPP.
     - Scrapes `epp_curr` and `vllm_curr` and computes the exact per-request deltas:
       - `epp_render_calls_delta` (`llm_d_epp_token_producer_render_request_total{status="success"}`)
       - `epp_kv_messages_received_delta` (`llm_d_epp_kv_cache_events_messages_received_total`)
       - `epp_kv_index_admissions_delta` (`llm_d_epp_kv_cache_index_admissions_total`)
       - `epp_kv_lookup_hits_blocks_delta` (`llm_d_epp_kv_cache_index_lookup_hits_total`)
       - `epp_predicted_cached_tokens_delta` (`llm_d_epp_prefix_predicted_cached_tokens_sum`)
       - `vllm_actual_prefix_queries_delta` and `vllm_actual_prefix_hits_delta`, plus `selected_pod` (the Pod whose `vllm:request_success_total` increased by `+1.0`).

## 6. Observed Results (From Stored Evidence Artifacts)
From [`artifacts/test-results/audit-2026-10-22/T04-precise-prefix-cache.json`](../../artifacts/test-results/audit-2026-10-22/T04-precise-prefix-cache.json):

| Request ID | Phase | Selected Pod | Render Calls $\Delta$ | ZMQ Msgs $\Delta$ | KV Index Admissions $\Delta$ | KV Lookup Hits (Blocks) $\Delta$ | EPP Predicted Cached Tokens $\Delta$ | vLLM Actual Queries $\Delta$ | vLLM Actual Hits $\Delta$ | Latency (s) |
|---|---|---|---|---|---|---|---|---|---|---|
| `t04-req-0-1792703241743` | `cold_seed` | `87nlp` | `+1.0` | `+1.0` | **`+36.0`** | `0.0` | `0.0` | `1,156.0` | `0.0` | `1.1220s` |
| `t04-req-1-1792703252474` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | `1,156.0` | **`1,088.0`** | `1.0240s` |
| `t04-req-2-1792703263056` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | `1,156.0` | **`1,088.0`** | **`0.8993s`** |
| `t04-req-3-1792703273772` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | `1,156.0` | **`1,088.0`** | `0.8920s` |
| `t04-req-4-1792703284201` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | `1,156.0` | **`1,088.0`** | `0.8751s` |
| `t04-req-5-1792703294647` | `warm_kv_indexed` | `87nlp` | `+1.0` | `+1.0` | `+19.0` | **`+17.0`** | **`1,088.0`** | `1,156.0` | **`1,088.0`** | `0.9094s` |

Identical request-level correlation (`+1.0` render call, `+17.0` block hits, `1,088.0` predicted == `1,088.0` actual hits across all 5 warm requests) was reproduced in [`repro-2026-10-22/T04-precise-prefix-cache.json`](../../artifacts/test-results/repro-2026-10-22/T04-precise-prefix-cache.json) (cold `1.1328s` -> warm `p50` `0.8906s` on pod `flh2j`) and [`gap-closure-2026-10-23/repro-subset-T00-T04/T04-precise-prefix-cache.json`](../../artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T04-precise-prefix-cache.json) (cold `1.1066s` -> warm `p50` `0.9317s` on pod `mjlnt`).

## 7. Metric Definitions & How to Interpret Results
- **`epp_kv_lookup_hits_blocks_delta: 17.0` $\leftrightarrow$ `epp_predicted_cached_tokens_delta: 1088.0` $\leftrightarrow$ `vllm_actual_prefix_hits_delta: 1088.0`**:
  - Because `blockSizeTokens: 64`, $17 \text{ blocks} \times 64 \text{ tokens/block} = 1,088 \text{ tokens}$.
  - On `t04-req-0` (cold seed), `0` blocks were in `kvBlockIndex`, so EPP predicted `0.0` cached tokens, routed to `87nlp`, and `87nlp` computed prefill on all `1,156` tokens (`0.0` actual hits) while publishing ZMQ `BlockStored` events for the newly cached blocks (`+36.0` index admissions = `18` speculative + `18` ZMQ-confirmed blocks).
  - On `t04-req-1..5`, EPP called `/v1/completions/render` (`+1.0`), hashed the `1,156` tokens into `18` full 64-token blocks, matched the first **`17` blocks** in `kvBlockIndex` on `87nlp`, predicted **`1,088.0` cached tokens**, routed the request to `87nlp`, and `87nlp` reported **`1,088.0` actual prefix cache token hits** (`94.12%` of the `1,156`-token prompt!).

## 8. What the Evidence Proves
- Precise Prefix-Cache Routing (`token-producer` `/v1/completions/render` + ZMQ `kvEventsConfig` on ports `5556`/`5559` + `precise-prefix-cache-producer` `kvBlockIndex`) is 100% functional on CPU-only vLLM (`v0.31.0`) and `llm-d` (`v1.0.0`).
- EPP's `xxh64` 64-token block hashing matches vLLM's internal prefix-cache block manager to the exact block and token (`17` blocks = `1,088` tokens).

## 9. What the Evidence Does Not Prove
- `T04` tests sequential requests without KV-cache eviction; the observed `1,088 == 1,088` equality is verified evidence for these measured requests, not a guarantee that predicted hits will never diverge under concurrent cache eviction races.
- `T04` does not prove that Precise routing is always faster in wall-clock time than Approximate routing: because `token-producer` makes an extra HTTP `POST /v1/completions/render` call per request (`~150–250ms` overhead), warm request latency in `T04` (`~0.899s`) includes that render hop (see [`T11`](./T11-cache-routing-ablation.md)).

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- `run_t04()` sleeps `0.8s` between sequential requests to allow asynchronous ZMQ `PUB` messages and Prometheus metric updates to settle cleanly between per-request scrapes.

## 11. Exact Historical Evidence Paths
- Primary Audited Run: [`artifacts/test-results/audit-2026-10-22/T04-precise-prefix-cache.json`](../../artifacts/test-results/audit-2026-10-22/T04-precise-prefix-cache.json)
- Clean Subset Reproducibility Run 1: [`artifacts/test-results/repro-2026-10-22/T04-precise-prefix-cache.json`](../../artifacts/test-results/repro-2026-10-22/T04-precise-prefix-cache.json)
- Gap-Closure Subset Repro Run: [`artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T04-precise-prefix-cache.json`](../../artifacts/test-results/gap-closure-2026-10-23/repro-subset-T00-T04/T04-precise-prefix-cache.json)
- Initial Baseline Run: [`artifacts/test-results/T04-precise-prefix-cache.json`](../../artifacts/test-results/T04-precise-prefix-cache.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
python3 scripts/benchmark_runner.py --tests T04 --output-dir artifacts/test-results/manual-recheck
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires vLLM started with `--enable-scale-out` and `--kv-events-config`, plus TCP ports `5556` and `5559` open between `system-pool` and `cpu-inference-pool`.
- **Safety & Cluster Impact**: Upgrades the `llm-d-router` Helm release to `precise-prefix-cache-values.yaml` (subsequent tests `T05`+ switch it back to `optimized-baseline`).

## 14. Concise Conclusion
`T04` passed across all three audited runs with exact per-request correlation (`+1.0` render call, `+17.0` KV block hits, and `1,088.0` predicted == `1,088.0` actual vLLM cached tokens across every warm request), proving that ZMQ KV-event indexing and `/v1/completions/render` work seamlessly on CPU.

---

**Previous Test**: [**`T03 — Approximate Prefix-Cache Routing`**](./T03-approximate-prefix-cache-routing.md) | **Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T05 — Load-Aware Routing & Concurrency Benchmark`**](./T05-load-and-concurrency.md)
