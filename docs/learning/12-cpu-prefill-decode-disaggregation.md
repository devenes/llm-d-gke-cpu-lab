# Chapter 12 — Prefill/Decode (P/D) Disaggregation on CPU: Feasibility & Limits

This chapter explains **Prefill/Decode (P/D) Disaggregation**, why large-scale accelerator deployments separate prefill and decode workers, why we evaluate the **Control Plane** and **Data Plane** separately in [`T08`](../tests/T08-pd-disaggregation-feasibility.md), and why real P/D KV-cache tensor transfer is classified **`NOT_SUPPORTED`** on `vllm-openai-cpu:v0.31.0`.

---

## 1. What Prefill/Decode (P/D) Disaggregation Means

In our default deployment (`experimental-small-vllm-decode`), every vLLM replica is **co-located (monolithic)**: the same Pod executes both the **Prefill phase** (computing initial $K, V$ tensors across all prompt tokens) and the **Decode phase** (generating output tokens one by one) for any request routed to it.

In **Prefill/Decode (P/D) Disaggregation**, the inference fleet is split into two specialized worker pools:
1. **Prefill Workers (`llm-d.ai/role: prefill`)**: Optimized for high-throughput parallel matrix-matrix multiplication (`GEMM`). They ingest the prompt, compute the $K$ and $V$ attention tensors for all prompt tokens, and transfer those KV tensors over the network to a Decode Worker.
2. **Decode Workers (`llm-d.ai/role: decode`)**: Optimized for low-latency sequential token generation (`GEMV`) and large KV-cache memory capacity. They receive the pre-computed KV tensors from the Prefill Worker and stream the output tokens to the client without ever running prefill computation.

### Why Some Accelerator Deployments Separate Prefill and Decode
When a single replica mixes prefill and decode in continuous batching, a newly arriving request with a 4,000-token prompt forces an expensive prefill pass that pauses or slows down the next decode step for all currently streaming users on that replica (**prefill-decode interference**, which spikes Inter-Token Latency `ITL`). Separating Prefill and Decode workers isolates `TTFT` (prefill) from `ITL` (decode).

---

## 2. Control Plane vs. Data Plane in P/D Disaggregation

To run P/D disaggregation in `llm-d`, **two completely separate subsystems** must work together:

```mermaid
flowchart TB
  subgraph ControlPlane["1. Control Plane: llm-d-router-epp (Verified on CPU: PASS)"]
    Decider["Plugin: always-disagg-pd-decider"]
    Handler["Plugin: disagg-profile-handler"]
    ProfPrefill["Scheduling Profile: prefill<br/>(prefill-filter + prefix-cache-affinity-filter + token-load-scorer)"]
    ProfDecode["Scheduling Profile: decode<br/>(decode-filter + active-request-scorer)"]
    Decider --> Handler
    Handler --> ProfPrefill
    Handler --> ProfDecode
  end

  subgraph DataPlane["2. Data Plane: vllm-openai-cpu:v0.31.0 (Audited Status: NOT_SUPPORTED)"]
    KVFactory["vLLM KVConnectorFactory<br/>Resolves NixlPullConnector, LMCacheConnectorV1, MooncakeConnector"]
    MissingLibs["Missing Native KV-Transfer Transport Libraries in CPU Image:<br/>- nixl: ModuleNotFoundError: No module named 'nixl'<br/>- ucx: ModuleNotFoundError: No module named 'ucx'<br/>- mooncake: ModuleNotFoundError: No module named 'mooncake'<br/>- lmcache: ModuleNotFoundError: No module named 'lmcache'<br/>+ CpuPlatform lacks NIXL RDMA buffer registration"]
    KVFactory --> MissingLibs
  end

  ControlPlane -.->|"Requires Data-Plane KV Tensor Transfer"| DataPlane
```

### 2.1 The Control Plane (`llm-d-router-epp`) — Verified `PASS` on CPU
Configured in [`deploy/llm-d/pd-disaggregation-values.yaml`](../../deploy/llm-d/pd-disaggregation-values.yaml):
- Loads `always-disagg-pd-decider`, `disagg-profile-handler`, `prefill-filter`, and `decode-filter`.
- Defines two separate `schedulingProfiles`:
  - **`prefill` profile**: Uses `prefill-filter`, `prefix-cache-affinity-filter` (`peakPrefillThroughput: 350`), `token-load-scorer`, and `max-score-picker` to select a Prefill Pod.
  - **`decode` profile**: Uses `decode-filter`, `active-request-scorer`, and `max-score-picker` to select a Decode Pod.
- In [`T08`](../tests/T08-pd-disaggregation-feasibility.md) ([`gap-closure-2026-10-23/T08-pd-feasibility.json`](../../artifacts/test-results/gap-closure-2026-10-23/T08-pd-feasibility.json#L27-L36)), we upgraded the live `llm-d-router` Helm release to `pd-disaggregation-values.yaml` and verified that `llm-d-router-epp` loaded all four P/D plugins and reached `Ready: True` with zero errors (`control_plane_pd_scheduling_status: "PASS"`).

### 2.2 The Data Plane (`vllm-openai-cpu:v0.31.0`) — Audited `NOT_SUPPORTED` on CPU
Once EPP selects a Prefill Pod and a Decode Pod, the Prefill Pod must physically transfer the computed **KV-cache floating-point tensors** (tens of megabytes per request even for a 0.5B model) from the Prefill Pod's memory to the Decode Pod's memory using a vLLM **`KVConnector`** (`--kv-transfer-config`).

In [`T08`](../tests/T08-pd-disaggregation-feasibility.md), we ran an in-cluster diagnostic Pod ([`deploy/model-server/overlays/experimental-small/pd-experiment/pd-probe-pod.yaml`](../../deploy/model-server/overlays/experimental-small/pd-experiment/pd-probe-pod.yaml)) on the `c3-standard-22` node using the exact `docker.io/vllm/vllm-openai-cpu:v0.31.0` image to inspect `vllm.platforms.current_platform` and `KVConnectorFactory`:

1. **Platform Identification**:
   - `current_platform`: `<vllm.platforms.cpu.CpuPlatform>` (`device_type: "cpu"`, `is_cuda: false`, `is_cpu: true`).
2. **Registered Connector Classes**:
   - Calling `KVConnectorFactory.get_connector_class(KVTransferConfig(kv_connector=cname, kv_role="kv_both"))` successfully resolved the Python wrapper classes `NixlPullConnector`, `LMCacheConnectorV1`, `MooncakeConnector`, and `ExampleConnector`.
3. **Missing Native Transport Libraries in `vllm-openai-cpu:v0.31.0`**:
   - Attempting to import the underlying transport libraries required to instantiate those connectors for network P/D transfer failed with `ModuleNotFoundError`:
     - **`nixl`** (NVIDIA Inference Xfer Library): `ModuleNotFoundError: No module named 'nixl'`
     - **`ucx`** (`ucp` / OpenUCX): `ModuleNotFoundError: No module named 'ucx'`
     - **`mooncake`**: `ModuleNotFoundError: No module named 'mooncake'`
     - **`lmcache`**: `ModuleNotFoundError: No module named 'lmcache'`
   - Furthermore, `CpuPlatform` in vLLM `v0.31.0` does not implement NIXL RDMA/shared-memory buffer registration hooks required by `NixlConnector`.

---

## 3. Why a Successful Diagnostic Probe Does Not Mean `PASS` for the Capability

During our engineering audit, we corrected an important reporting distinction in [`T08`](../tests/T08-pd-disaggregation-feasibility.md):
- Previously, `T08` was labeled `PASS` merely because the feasibility investigation executed cleanly.
- In our audited two-dimensional classification:
  - **`execution_status: "PASS"`**: The diagnostic probe pod and EPP control-plane check executed without harness errors.
  - **`control_plane_pd_scheduling_status: "PASS"`**: EPP's P/D scheduling plugins load and run on CPU.
  - **`data_plane_kv_transfer_status: "NOT_SUPPORTED"`** and **overall `status: "NOT_SUPPORTED"`**: Genuine CPU-to-CPU P/D KV-cache tensor transfer is not supported in `docker.io/vllm/vllm-openai-cpu:v0.31.0`.

> [!WARNING]
> **Why `ExampleConnector` Is Not a Real P/D Solution**:
> Although `ExampleConnector` imports in Python without external C++ libraries, it is a local debugging/disk-file connector in vLLM and does not implement network KV-tensor streaming between disaggregated Prefill and Decode Pods. We strictly refuse to simulate P/D disaggregation with fake connectors and report the capability honestly as `NOT_SUPPORTED`.

---

## 4. What Would Be Required to Enable P/D Disaggregation on CPU in the Future

Even if the software dependencies were added, CPU-only P/D disaggregation over standard TCP/VPC networking faces fundamental physics and systems hurdles:
1. **Software Requirements**:
   - Building a custom `vllm-openai-cpu` container image compiled with **OpenUCX (`ucx-py`)**, **NIXL POSIX/TCP backend**, or **LMCache (`lmcache`)** with CPU tensor serialization support.
   - Extending `vllm.platforms.cpu.CpuPlatform` to register host DRAM KV-cache pages with the transfer engine.
2. **Hardware & Network Bandwidth Trade-offs**:
   - On `Qwen/Qwen2.5-0.5B-Instruct`, a 1,024-token prompt on CPU takes `~200–250ms` to prefill, and with Prefix-Cache Routing (`T03`/`T04`/`T11`), warm requests reuse `97.6%` of those KV blocks in local RAM in `< 1ms`.
   - Copying tens of megabytes of uncompressed BF16 KV tensors across standard TCP sockets between two VMs would add network serialization and TCP latency comparable to—or slower than—simply computing prefill locally on Intel AMX (`c3-standard-22`).
   - Consequently, for CPU-only inference on GKE, **co-located prefill+decode replicas paired with `llm-d` Prefix-Cache-Aware Routing (`T03` / `T04` / `T11`)** is both the supported and architecturally superior design.

---

**Previous Chapter**: [**Chapter 11 — Scaling, CPU Scheduling Math, HPA, and Rolling Updates**](./11-scaling-scheduling-and-rollouts.md)  
**Next Chapter**: [**Chapter 13 — Security, Quotas, Cost Analysis, and Lifecycle Operations**](./13-security-cost-and-operations.md)
