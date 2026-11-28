# `T08` — Prefill/Decode (P/D) Disaggregation Feasibility on CPU

## 1. Purpose and Learning Objectives
`T08` investigates the technical feasibility and limitations of **Prefill/Decode (P/D) Disaggregation** on CPU-only infrastructure using `llm-d` `v1.0.0` and `docker.io/vllm/vllm-openai-cpu:v0.31.0`. Its learning objectives are to:
1. Evaluate the **Control Plane (`llm-d-router-epp`)** and **Data Plane (`vllm-openai-cpu:v0.31.0`)** separately rather than conflating them.
2. Verify whether EPP's P/D scheduling plugins (`always-disagg-pd-decider`, `disagg-profile-handler`, `prefill-filter`, `decode-filter`) load and run on CPU (`control_plane_pd_scheduling_status: "PASS"`).
3. Empirically probe the `vllm-openai-cpu:v0.31.0` container on the `c3-standard-22` node to determine whether vLLM's `KVConnectorFactory` and underlying KV-tensor transport libraries (`nixl`, `ucx`, `mooncake`, `lmcache`) are supported on CPU (`data_plane_kv_transfer_status: "NOT_SUPPORTED"`).
4. Demonstrate honest two-dimensional engineering reporting: reporting **`execution_status: "PASS"`** (the diagnostic test executed cleanly) alongside **`capability_status: "NOT_SUPPORTED"`** and **overall `status: "NOT_SUPPORTED"`**.

## 2. Hypothesis / Question Investigated
- **Question**: Can `llm-d` `v1.0.0` and `docker.io/vllm/vllm-openai-cpu:v0.31.0` execute disaggregated Prefill-to-Decode KV-cache tensor transfers on CPU-only GKE nodes without GPUs or RDMA?

## 3. Relevant Infrastructure and Components
- **Control-Plane P/D Helm Values**: [`deploy/llm-d/pd-disaggregation-values.yaml`](../../deploy/llm-d/pd-disaggregation-values.yaml)
- **Data-Plane Diagnostic Probe Pod Manifest**: [`deploy/model-server/overlays/experimental-small/pd-experiment/pd-probe-pod.yaml`](../../deploy/model-server/overlays/experimental-small/pd-experiment/pd-probe-pod.yaml)
- **Evaluated Container Image**: `docker.io/vllm/vllm-openai-cpu:v0.31.0` on `c3-standard-22`
- **Runner Function**: `run_t08()` in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py#L1424-L1525)

## 4. Test Setup and Important Configuration
- **Audit Fix to `pd-probe-pod.yaml`**:
  - In vLLM `v0.31.0`, `KVConnectorFactory.get_connector_class(kv_transfer_config)` expects a `vllm.config.KVTransferConfig` object (accessing `kv_transfer_config.kv_connector`), not a raw string.
  - During the audit, we updated [`pd-probe-pod.yaml`](../../deploy/model-server/overlays/experimental-small/pd-experiment/pd-probe-pod.yaml) to pass `KVTransferConfig(kv_connector=cname, kv_role="kv_both")`, allowing the probe to accurately resolve the Python connector classes (`NixlPullConnector`, `LMCacheConnectorV1`, `MooncakeConnector`, `ExampleConnector`) and then test importing their native C++/Python transport modules (`nixl`, `ucx`, `mooncake`, `lmcache`).

## 5. Step-by-Step Explanation of What the Test Runner Does
1. **Control-Plane P/D Verification (`pd-disaggregation-values.yaml`)**:
   - Upgrades `llm-d-router` using [`deploy/llm-d/pd-disaggregation-values.yaml`](../../deploy/llm-d/pd-disaggregation-values.yaml) (`always-disagg-pd-decider`, `disagg-profile-handler`, `prefill-filter`, `decode-filter`).
   - Waits for `Deployment/llm-d-router-epp` rollout completion and verifies that the `epp` container is `Ready: True` with all four P/D plugins loaded cleanly (`epp_pod_ready_with_pd_plugins: true`).
2. **Data-Plane Empirical Container Probe (`pd-probe-pod.yaml`)**:
   - Deletes any prior `vllm-cpu-pd-feasibility-probe` Pod, applies [`pd-probe-pod.yaml`](../../deploy/model-server/overlays/experimental-small/pd-experiment/pd-probe-pod.yaml) on `cpu-inference-pool` (`c3-standard-22`), and waits for `Phase == Succeeded`.
   - Parses the JSON output logged by the probe container (`empirical_container_probe`) and deletes the completed probe Pod.
3. **Router Restoration**:
   - Switches `llm-d-router` back to `optimized-baseline` mode and waits for rollout completion so the cluster returns to steady state.

## 6. Observed Results (From Stored Evidence Artifacts)
From [`artifacts/test-results/gap-closure-2026-10-23/T08-pd-feasibility.json`](../../artifacts/test-results/gap-closure-2026-10-23/T08-pd-feasibility.json) and [`artifacts/test-results/audit-2026-10-22/T08-pd-feasibility.json`](../../artifacts/test-results/audit-2026-10-22/T08-pd-feasibility.json):

| Dimension / Check | Observed Value | Classification |
|---|---|---|
| **Overall `status` / `capability_status`** | **`NOT_SUPPORTED`** | Honest capability status |
| **`execution_status`** | **`PASS`** | Diagnostic probe & control-plane test executed cleanly |
| **`control_plane_pd_scheduling_status`** | **`PASS`** | `epp` Ready with `always-disagg-pd-decider`, `disagg-profile-handler`, `prefill-filter`, `decode-filter` |
| **`data_plane_kv_transfer_status`** | **`NOT_SUPPORTED`** | Missing transport libraries in `vllm-openai-cpu:v0.31.0` |
| **`vllm.platforms.current_platform`** | `<vllm.platforms.cpu.CpuPlatform>` (`device_type: "cpu"`, `is_cuda: false`, `is_cpu: true`) | CPU platform confirmed |
| **Registered Connectors in `KVConnectorFactory._registry`** | `17` connectors (`NixlConnector`, `NixlPullConnector`, `NixlPushConnector`, `LMCacheConnectorV1`, `MooncakeConnector`, `ExampleConnector`, etc.) | Python registry present |
| **`KVConnectorFactory.get_connector_class(...)` Resolution** | `NixlConnector` -> `NixlPullConnector`; `LMCacheConnectorV1` -> `LMCacheConnectorV1`; `MooncakeConnector` -> `MooncakeConnector` | Wrapper classes importable |
| **`import nixl`** | `installed: false` (`ModuleNotFoundError: No module named 'nixl'`) | **Missing in CPU image** |
| **`import ucx`** | `installed: false` (`ModuleNotFoundError: No module named 'ucx'`) | **Missing in CPU image** |
| **`import mooncake`** | `installed: false` (`ModuleNotFoundError: No module named 'mooncake'`) | **Missing in CPU image** |
| **`import lmcache`** | `installed: false` (`ModuleNotFoundError: No module named 'lmcache'`) | **Missing in CPU image** |
| **`import torch` / `import zmq`** | `torch: 2.13.0+cpu` (`installed: true`), `zmq: 27.2.0` (`installed: true`) | Present (supports CPU inference & `T04` ZMQ events) |

## 7. Metric Definitions & How to Interpret Results
- **`execution_status: "PASS"` vs. `capability_status: "NOT_SUPPORTED"`**:
  - `execution_status: "PASS"` means our automated test harness (`run_t08()`) and Kubernetes probe Pod ran to completion without crashing or timing out.
  - `capability_status: "NOT_SUPPORTED"` (and overall `status: "NOT_SUPPORTED"`) means the tested capability—real network KV-cache tensor transfer between disaggregated Prefill and Decode workers on CPU—is **not supported** by the upstream `vllm-openai-cpu:v0.31.0` container image.

## 8. What the Evidence Proves
- The `llm-d` `v1.0.0` Router/EPP control plane (`always-disagg-pd-decider`, `disagg-profile-handler`, `prefill-filter`, `decode-filter`) is hardware-agnostic and runs cleanly on CPU (`PASS`).
- The upstream `docker.io/vllm/vllm-openai-cpu:v0.31.0` container image omits `nixl`, `ucx`, `mooncake`, and `lmcache`, and `CpuPlatform` lacks NIXL RDMA buffer registration, making P/D data-plane KV transfer `NOT_SUPPORTED` on this CPU stack.

## 9. What the Evidence Does Not Prove
- `T08` does not claim that CPU P/D disaggregation is theoretically impossible—only that it is unsupported in the official `vllm-openai-cpu:v0.31.0` release image without custom-compiling a CPU KV-transfer backend (such as LMCache TCP or NIXL POSIX/TCP).

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- In the original pre-audit run ([`artifacts/test-results/baseline-2026-10-22/T08-pd-feasibility.json`](../../artifacts/test-results/baseline-2026-10-22/T08-pd-feasibility.json)), `T08` was labeled `"status": "PASS"` because the investigation succeeded; our audit reclassified `status` to `"NOT_SUPPORTED"` so summary tables never imply that CPU P/D disaggregation works end-to-end.

## 11. Exact Historical Evidence Paths
- Gap-Closure Audit Run: [`artifacts/test-results/gap-closure-2026-10-23/T08-pd-feasibility.json`](../../artifacts/test-results/gap-closure-2026-10-23/T08-pd-feasibility.json)
- Primary Audited Run: [`artifacts/test-results/audit-2026-10-22/T08-pd-feasibility.json`](../../artifacts/test-results/audit-2026-10-22/T08-pd-feasibility.json)
- Initial Baseline Run (prior to reclassification): [`artifacts/test-results/baseline-2026-10-22/T08-pd-feasibility.json`](../../artifacts/test-results/baseline-2026-10-22/T08-pd-feasibility.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
python3 scripts/benchmark_runner.py --tests T08 --output-dir artifacts/test-results/manual-recheck
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires `llm-d-router` and `cpu-inference-pool`.
- **Safety & Cluster Impact**: Temporarily switches `llm-d-router` to `pd-disaggregation-values.yaml`, runs a short-lived one-shot Pod `vllm-cpu-pd-feasibility-probe` (`restartPolicy: Never`), deletes the probe Pod, and restores `llm-d-router` to `optimized-baseline`.

## 14. Concise Conclusion
`T08` completed with `execution_status: PASS`, `control_plane_pd_scheduling_status: PASS`, and `capability_status: NOT_SUPPORTED` (overall `status: NOT_SUPPORTED`), establishing with empirical container-level evidence why CPU-only deployments should use co-located prefill+decode replicas with prefix-cache routing (`T03`/`T04`/`T11`) rather than P/D disaggregation.

---

**Previous Test**: [**`T07 — Pod Scaling, Rollout & Recovery`**](./T07-scaling-and-recovery.md) | **Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T09 — Infrastructure Consistency & Safety Audit`**](./T09-infrastructure-consistency.md)
