# Chapter 09 — Traffic Flow Control, Priority Bands, and Overload Shedding

This chapter explains how `llm-d` protects CPU model-serving replicas from saturation and head-of-line blocking using the **`flowControl`** feature gate, **`concurrency-detector`**, and **`InferenceObjective` priority bands**, grounded in our A/B experiment ([`T06`](../tests/T06-flow-control-ab.md)) and 18-request overload burst test ([`T12`](../tests/T12-overload-and-recovery.md)).

---

## 1. Queueing, Service Capacity, Saturation, and Overload in LLM Serving

Every vLLM replica has a finite concurrent execution capacity determined by its CPU cores and KV-cache memory. When incoming request arrival rate $\lambda$ exceeds the pool's service rate $\mu$:
- **Without Router Flow Control**: Every request is forwarded immediately to vLLM's internal waiting queue (`vllm:num_requests_waiting`). Because vLLM processes waiting requests largely in arrival order (First-Come, First-Served), a sudden burst of 12 long background batch jobs will monopolize the replicas. An interactive user query arriving 400ms later gets stuck behind all 12 batch jobs (**Head-of-Line Blocking**), and if the burst continues, memory exhaustion or client timeouts cascade across the fleet.
- **With `llm-d` Flow Control**: The Endpoint Picker (`epp`) enforces a strict **in-flight concurrency limit per replica** (`concurrency-detector`). Once all replicas reach their active concurrency limit, `epp` holds excess requests in **priority-band queues** at the router layer:
  1. High-priority interactive requests (`priority: 100`) jump ahead of queued batch requests (`priority: -10`) the instant a replica slot frees up.
  2. Excess low-priority requests beyond the band's queue capacity (`maxRequests: "6"`) are **shed immediately at the router** with **HTTP `429 Too Many Requests`** (`x-llm-d-request-dropped-reason: rejected-saturated`) in `< 1s`, protecting the vLLM Pods from overload.

---

## 2. How Flow Control Is Configured in This Lab

Flow control is configured in [`deploy/llm-d/flow-control-values.yaml`](../../deploy/llm-d/flow-control-values.yaml) and paired with the `InferenceObjective` resources in [`deploy/llm-d/objectives.yaml`](../../deploy/llm-d/objectives.yaml):

```yaml
        apiVersion: llm-d.ai/v1
        kind: EndpointPickerConfig
        featureGates:
          - flowControl
        plugins:
          - type: queue-scorer
          - type: kv-cache-utilization-scorer
          - type: prefix-cache-scorer
          - type: round-robin-fairness-policy
          - type: fcfs-ordering-policy
          - type: concurrency-detector
            parameters:
              maxConcurrency: 2
              concurrencyMode: requests
              headroom: 0.0
        flowControl:
          maxBytes: "1Gi"
          maxRequests: "100"
          defaultRequestTTL: "90s"
          saturationDetector:
            pluginRef: concurrency-detector
          priorityBands:
            - priority: 100
              maxRequests: "50"
              fairnessPolicyRef: round-robin-fairness-policy
              orderingPolicyRef: fcfs-ordering-policy
            - priority: 0
              maxRequests: "30"
              fairnessPolicyRef: round-robin-fairness-policy
              orderingPolicyRef: fcfs-ordering-policy
            - priority: -10
              maxRequests: "6"
              fairnessPolicyRef: round-robin-fairness-policy
              orderingPolicyRef: fcfs-ordering-policy
```

### Key Parameters Explained
1. **`concurrency-detector` (`maxConcurrency: 2`, `headroom: 0.0`)**:
   - With `2` Ready vLLM replicas in `experimental-small`, the pool's active dispatch capacity is $2 \text{ replicas} \times 2 \text{ requests/replica} = \mathbf{4 \text{ concurrent in-flight requests}}$.
   - As soon as `4` requests are actively running on the vLLM pods, `llm_d_epp_flow_control_pool_saturation` reaches `1.0`, and any 5th+ concurrent request is placed into its corresponding `priorityBand` queue inside EPP.
2. **Three Priority Bands (`100`, `0`, `-10`)**:
   - **Band `100` (`premium-traffic`, `maxRequests: "50"`)**: Selected via request header `x-llm-d-inference-objective: premium-traffic`. Dequeued first whenever a replica slot opens.
   - **Band `0` (`standard-traffic`, `maxRequests: "30"`)**: Default band for unmarked or `standard-traffic` requests.
   - **Band `-10` (`best-effort-traffic`, `maxRequests: "6"`)**: Selected via `x-llm-d-inference-objective: best-effort-traffic`. Dequeued only when Bands `100` and `0` are empty. Holds at most **`6` queued requests**; the 7th waiting request is immediately rejected with HTTP `429`.

```mermaid
flowchart LR
  subgraph Incoming["Concurrent Traffic Burst"]
    Prem["Premium Traffic<br/>(x-llm-d-inference-objective: premium-traffic)<br/>Priority: 100"]
    Best["Best-Effort Batch Traffic<br/>(x-llm-d-inference-objective: best-effort-traffic)<br/>Priority: -10"]
  end

  subgraph EPPFlow["EPP Flow Control Engine (concurrency-detector: maxConcurrency=2/pod = 4 pool slots)"]
    Band100["Priority Band 100 Queue<br/>(maxRequests: 50)<br/>Dispatched FIRST"]
    BandNeg10["Priority Band -10 Queue<br/>(maxRequests: 6)<br/>Dispatched LAST"]
    Shed["Immediate Fast-Fail Shedding<br/>HTTP 429 Too Many Requests<br/>Header: x-llm-d-request-dropped-reason: rejected-saturated"]
  end

  subgraph Pool["vLLM CPU Pool (2 Replicas x 2 Slots = 4 Active)"]
    Pod1["vLLM Pod 1 (2/2 active)"]
    Pod2["vLLM Pod 2 (2/2 active)"]
  end

  Prem --> Band100
  Best -->|"Queue <= 6"| BandNeg10
  Best -->|"Queue > 6"| Shed
  Band100 ==>|"1st Dequeue Priority"| Pool
  BandNeg10 -.->|"Dequeued after Band 100 drains"| Pool
```

---

## 3. Empirical Evidence from `T06` (A/B Comparison) and `T12` (Overload & Recovery)

### 3.1 `T06`: Controlled A/B Comparison (`12` Batch + `4` Interactive Requests)
In [`T06`](../tests/T06-flow-control-ab.md) ([`audit-2026-10-22/T06-flow-control.json`](../../artifacts/test-results/audit-2026-10-22/T06-flow-control.json)), we launched an identical 16-worker concurrent burst (`12` `best-effort` requests generating `48` tokens each, plus `4` `premium` requests arriving `400ms` later generating `8` tokens each) under two configurations:

| Metric | Condition A: Flow Control Disabled (`optimized-baseline`, unprioritized) | Condition B: Flow Control Enabled (`flow-control` + `InferenceObjective` headers) |
|---|---|---|
| **Premium (`priority: 100`) Succeeded / Sent** | `4 / 4` (`0` HTTP `429`) | **`4 / 4` (`100%` succeeded, `0` HTTP `429`)** |
| **Best-Effort (`priority: -10`) Succeeded / Sent** | `12 / 12` (`0` HTTP `429`) | **`10 / 12` succeeded, `2 / 12` shed (`HTTP 429`)** |
| **Dropped Reason Header** | `[]` | **`["rejected-saturated"]`** |
| **Premium TTFT `p50` / `p95`** | `0.7490s` / `0.7642s` | **`3.3214s` / `3.3601s`** (`2.14x` faster than Best-Effort `p95`!) |
| **Best-Effort TTFT `p50` / `p95`** | `0.8367s` / `0.9391s` | **`4.2660s` / `7.1840s`** |
| **EPP Priority `100` Dispatched $\Delta$** | `0.0` | **`+4.0`** |
| **EPP Priority `-10` Dispatched $\Delta$** | `0.0` | **`+12.0`** |
| **EPP `RejectedCapacity` $\Delta$** | `0.0` | **`+2.0`** |

**How to Interpret the `T06` Latency Numbers**:
- Why was overall TTFT lower in Condition A (`~0.75–0.84s`) than in Condition B (`3.32s` premium / `4.27s` best-effort)?
  - In **Condition A (`flowControl` disabled)**, all 16 requests were pushed simultaneously into the 2 vLLM pods (`8` concurrent sequences per pod, matching vLLM's `--max-num-seqs=8`), so vLLM batched all 16 prefill passes concurrently without router queueing.
  - In **Condition B (`flowControl` enabled)**, we intentionally set **`maxConcurrency: 2` per pod** (`4` active slots across the pool) to force pool saturation at concurrency `> 4`. Consequently:
    1. Of the `12` initial `best-effort` requests, `4` immediately occupied all `4` active vLLM slots (`48` tokens of decode each, taking `~2.5–3.0s`), `6` filled the `priority: -10` queue (`maxRequests: "6"`), and **`2` were immediately shed with HTTP `429` (`rejected-saturated`)**.
    2. When the `4` `premium-traffic` (`priority: 100`) requests arrived `400ms` later, all 4 pod slots were busy executing the first wave of 48-token batch jobs. Because `flowControl` does not preempt an *already-running* forward pass mid-generation, the 4 `premium` requests waited `~2.5s` for the first wave to finish, **jumped ahead of all 6 queued `best-effort` requests**, and completed with **`3.3214s` `p50` / `3.3601s` `p95` TTFT**—whereas the queued `best-effort` requests waited until after `premium` finished, reaching **`7.1840s` `p95` TTFT**.

### 3.2 `T12`: 18-Request Overload Burst, Fast-Fail Shedding & Recovery
In [`T12`](../tests/T12-overload-and-recovery.md) ([`audit-2026-10-22/T12-overload-queueing-recovery.json`](../../artifacts/test-results/audit-2026-10-22/T12-overload-queueing-recovery.json)), we sent `18` concurrent `best-effort-traffic` requests (`max_tokens=32`):
1. **Deterministic Admission & Shedding**:
   - **`10` requests succeeded (`HTTP 200`)**: `4` admitted immediately into the 4 active pod slots + `6` admitted into the `maxRequests: "6"` priority `-10` queue (`3.5042s` `p50` TTFT, `6.3342s` `p95` TTFT).
   - **`8` excess requests were shed with `HTTP 429`**: Fast-fail median latency was **`0.7638s`** (`0` `5xx` errors, `0` pod restarts).
2. **Post-Burst Recovery**:
   - Immediately after the burst completed, `4 / 4` sequential probe requests succeeded (`HTTP 200`) with TTFT returning to steady state (**`0.6194s` `p50`**) and vLLM's `vllm:num_requests_running` gauge drained cleanly to **`0.0`**.

---

## 4. What `T06` and `T12` Prove—and What They Do Not Prove

- **What They Prove**: `llm-d` `v1.0.0`'s `flowControl` engine, `concurrency-detector`, and `InferenceObjective` (`llm-d.ai/v1`) priority bands work deterministically on CPU: they enforce per-pod concurrency caps, reorder queued requests by priority band (`100` ahead of `-10`), shed excess low-priority traffic with HTTP `429` (`rejected-saturated`) without crashing pods, and recover to baseline latency immediately after overload subsides.
- **What They Do Not Prove**: They do not establish production latency SLOs, nor do they implement mid-generation preemption inside vLLM (once a low-priority request is dispatched to vLLM under `maxConcurrency: 2`, a high-priority request arriving while all slots are occupied still waits for the active request slot to finish).

---

**Previous Chapter**: [**Chapter 08 — ZMQ KV Events, `/v1/*/render`, and Precise Prefix-Cache Routing**](./08-zmq-kv-events-and-precise-routing.md)  
**Next Chapter**: [**Chapter 10 — Observability, Prometheus Scraping, and Cloud Monitoring**](./10-observability-and-cloud-monitoring.md)
