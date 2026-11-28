# `T07` — Kubernetes Pod Scaling, Continuous-Traffic Rollout, and Failure Recovery

## 1. Purpose and Learning Objectives
`T07` tests the Kubernetes lifecycle resilience of the CPU-only vLLM model-serving tier (`Deployment/experimental-small-vllm-decode`) and its dynamic coordination with `llm-d-router-epp`:
1. Verifies manual horizontal Pod scaling across **`1 -> 2 -> 3` replicas** on the `c3-standard-22` node and confirms that EPP's `llm_d_epp_ready_endpoints` gauge tracks `1.0 -> 2.0 -> 3.0` accurately.
2. Explicitly records node placement (`unique_inference_nodes: 1`, `co_located_on_single_node: true`) and distinguishes **Pod replica scaling (`PASS`)** from **GKE cluster node autoscaling (`NOT_APPLICABLE` in `experimental-small`)**.
3. Proves **zero-downtime self-healing (`100%` availability, `5/5` requests)** when an active vLLM Pod is deleted while continuous inference traffic is flowing through the router.
4. Proves **zero-downtime rolling update (`100%` availability, `5/5` requests)** at steady-state `replicas: 2` using `maxSurge: 1, maxUnavailable: 0`.

## 2. Hypothesis / Question Investigated
- **Question**: Can `Deployment/experimental-small-vllm-decode` scale cleanly between `1`, `2`, and `3` Pods on the `c3-standard-22` node, and can `llm-d-router-epp` maintain `100%` continuous request availability during both active Pod deletion and a `replicas: 2` rolling restart?

## 3. Relevant Infrastructure and Components
- **Deployment**: `Deployment/experimental-small-vllm-decode` ([`deploy/model-server/base/decode-deployment.yaml`](../../deploy/model-server/base/decode-deployment.yaml))
  - `strategy: { type: RollingUpdate, rollingUpdate: { maxSurge: 1, maxUnavailable: 0 } }`
  - `lifecycle.preStop.exec.command: ["/bin/sleep", "15"]`
  - `terminationGracePeriodSeconds: 75`
- **Inference Node**: `gke-llm-d-cpu-lab-cpu-inference-pool-b8d9470b-ghm4` (`c3-standard-22`, `21,875m` allocatable CPU)
- **Router**: `Deployment/llm-d-router-epp` (`optimized-baseline` mode)
- **Runner Function**: `run_t07()` and `continuous_router_load()` in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py#L1268-L1421)

## 4. Test Setup and Important Configuration
- Each vLLM Pod requests `6,000m` CPU (`6` vCPUs) and `12Gi` memory.
- On the single `c3-standard-22` node (`21,875m` allocatable CPU, `740m` system DaemonSets), up to `3` Pods (`18,740m` total) can run simultaneously, which also allows a rolling update at `replicas: 2` to schedule `1` surge Pod (`3rd` pod on the node) before terminating an old Pod.
- Whenever a new Pod is created during scaling or rollout, `warmup_ready_pods()` warms its Torch/OneDNN decode graph so latency measurements reflect steady-state routing.

## 5. Step-by-Step Explanation of What the Test Runner Does
1. Restores `llm-d-router` to `optimized-baseline` mode.
2. **Step 1 (`1_scale_to_1_replica`)**: Scales `experimental-small-vllm-decode` to `replicas=1`, waits for rollout, verifies `epp_ready_endpoints == 1.0`, and sends a verification probe (`0.6182s` TTFT).
3. **Step 2 (`2_scale_to_2_replicas`)**: Scales to `replicas=2`, warms the new Pod, verifies `epp_ready_endpoints == 2.0`, and sends a verification probe (`0.6072s` TTFT).
4. **Step 3 (`3_scale_out_to_3_replicas_same_node`)**: Scales to `replicas=3`, warms the 3rd Pod, verifies `epp_ready_endpoints == 3.0`, records that all 3 Pods co-locate on `gke-llm-d-cpu-lab-cpu-inference-pool-b8d9470b-ghm4`, and sends a verification probe (`0.6260s` TTFT).
5. **Step 4 (`4_pod_deletion_under_continuous_traffic`)**:
   - Scales back to steady-state `replicas=2`.
   - Starts `continuous_router_load()` in a background thread (sending streaming `/v1/chat/completions` requests through `svc/llm-d-router-epp:80`).
   - Deletes one active vLLM Pod (`kubectl delete pod <target> --wait=false`), waits for the ReplicaSet to create and Ready the replacement Pod, warms it, stops the background load thread, and records `requests_sent`, `requests_succeeded`, and `availability_ratio`.
6. **Step 5 (`5_rolling_update_under_continuous_traffic`)**:
   - Starts `continuous_router_load()` in a background thread.
   - Triggers `kubectl rollout restart deployment/experimental-small-vllm-decode -n llm-d-cpu-lab` (`maxSurge: 1, maxUnavailable: 0`).
   - Waits for rollout completion (`kubectl rollout status`), warms the new ReplicaSet Pods (`flh2j`, `mjlnt`), and records continuous-traffic availability during the transition.
7. **Step 6 (`6_steady_state_2_replicas`)**: Confirms final steady state (`2` Ready Pods, `epp_ready_endpoints == 2.0`, `0.6046s` TTFT).

## 6. Observed Results (From Stored Evidence Artifacts)
From [`artifacts/test-results/audit-2026-10-22/T07-scaling-recovery.json`](../../artifacts/test-results/audit-2026-10-22/T07-scaling-recovery.json):

| Step | Expected Replicas | Ready Pods | Inference Nodes Used | `epp_ready_endpoints` | Continuous Traffic Sent / Succeeded | Availability Ratio | Continuous TTFT `p50` / `p95` | Post-Step Probe TTFT |
|---|---|---|---|---|---|---|---|---|
| **`1_scale_to_1_replica`** | `1` | `1` (`87nlp`) | `1` (`c3-standard-22`) | **`1.0`** | — | — | — | `0.6182s` |
| **`2_scale_to_2_replicas`** | `2` | `2` (`79r9b`, `87nlp`) | `1` (`c3-standard-22`) | **`2.0`** | — | — | — | `0.6072s` |
| **`3_scale_out_to_3_replicas_same_node`** | `3` | `3` (`79r9b`, `87nlp`, `gdkfl`) | `1` (`c3-standard-22`) | **`3.0`** | — | — | — | `0.6260s` |
| **`4_pod_deletion_under_continuous_traffic`** | `2` | `2` (`87nlp`, `jmtzm`) | `1` (`c3-standard-22`) | **`2.0`** | **`5 / 5`** | **`1.0` (`100%`)** | **`0.6249s` / `0.6533s`** | `0.6236s` |
| **`5_rolling_update_under_continuous_traffic`** | `2` | `2` (`flh2j`, `mjlnt`) | `1` (`c3-standard-22`) | **`2.0`** | **`5 / 5`** | **`1.0` (`100%`)** | **`0.6056s` / `0.6060s`** | `0.6392s` |
| **`6_steady_state_2_replicas`** | `2` | `2` (`flh2j`, `mjlnt`) | `1` (`c3-standard-22`) | **`2.0`** | — | — | — | `0.6046s` |

## 7. Metric Definitions & How to Interpret Results
- **`pod_replica_scaling_status: "PASS"` vs. `cluster_node_autoscaling_status: "NOT_APPLICABLE"`**:
  - `T07` explicitly records both fields so a reader never confuses Kubernetes Pod scaling (`1 -> 2 -> 3` Pods co-located on one `c3-standard-22` VM) with GKE Cluster Autoscaler node provisioning (`inference_max_nodes = 1` in `experimental-small`).
- **`availability_ratio: 1.0` (`5/5` requests)**:
  - During both Step 4 (Pod deletion) and Step 5 (rolling restart at `replicas: 2`), `100%` of continuous inference requests succeeded with `~0.61–0.62s` median TTFT because `preStop: sleep 15` and `maxSurge: 1, maxUnavailable: 0` kept at least one healthy Pod serving in `InferencePool/llm-d-router` at all times.

## 8. What the Evidence Proves
- The `c3-standard-22` node (`21,875m` allocatable CPU) cleanly schedules `1`, `2`, and `3` vLLM CPU Pods (`6,000m` request each), and EPP updates `llm_d_epp_ready_endpoints` (`1.0 -> 2.0 -> 3.0`) automatically.
- At `replicas: 2`, both active Pod deletion and rolling Deployment updates achieve `100%` request availability (`5/5`) under continuous traffic.

## 9. What the Evidence Does Not Prove
- `T07` does **not** prove node-failure high availability (since all Pods reside on one `c3-standard-22` VM).
- `T07` tests rolling updates at steady-state `replicas: 2` (`12,740m -> 18,740m` with surge); it does **not** prove that a rolling update with `maxSurge: 1, maxUnavailable: 0` can progress when starting from `replicas: 3` (which requires `24,740m > 21,875m` and is proven to stall in [`T14`](./T14-placement-capacity-and-hpa.md)).

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- As documented in [`T07-scaling-recovery.json`](../../artifacts/test-results/audit-2026-10-22/T07-scaling-recovery.json#L12) and refined in [`T14`](./T14-placement-capacity-and-hpa.md), the initial `node_placement_audit_note` in `T07` referenced the initial `50-vCPU` global quota cap; live quota reconciliation in `T14` subsequently proved that `CPUS_ALL_REGIONS` was granted to `300.0` vCPUs and a 2nd `c3-standard-22` node (`44/50` `C3_CPUS`) is feasible under quota (disabled only by Terraform `inference_max_nodes = 1`).
- `run_t07()` invokes `warmup_ready_pods()` on newly created Pods during transitions; in a production cluster without an external warmup harness, an `exec` `startupProbe` is required to avoid the ~90s first-decode JIT stall on new Pods.

## 11. Exact Historical Evidence Paths
- Primary Audited Run: [`artifacts/test-results/audit-2026-10-22/T07-scaling-recovery.json`](../../artifacts/test-results/audit-2026-10-22/T07-scaling-recovery.json)
- Initial Baseline Run: [`artifacts/test-results/baseline-2026-10-22/T07-scaling-recovery.json`](../../artifacts/test-results/baseline-2026-10-22/T07-scaling-recovery.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
python3 scripts/benchmark_runner.py --tests T07 --output-dir artifacts/test-results/manual-recheck
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires `Deployment/experimental-small-vllm-decode` and `llm-d-router-epp`.
- **Safety & Cluster Impact**: Mutates replica counts (`1 -> 2 -> 3 -> 2`), deletes 1 Pod, and rolls the vLLM Deployment (`~20` minutes total including CPU JIT warmups on 5 newly created Pods), restoring `replicas: 2` at completion.

## 14. Concise Conclusion
`T07` passed (`pod_replica_scaling_status: PASS`, `cluster_node_autoscaling_status: NOT_APPLICABLE`), verifying `1 -> 2 -> 3` Pod scaling on `c3-standard-22` and `100%` continuous-traffic availability during both Pod deletion and `replicas: 2` rolling updates.

---

**Previous Test**: [**`T06 — Flow Control A/B Test`**](./T06-flow-control-ab.md) | **Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T08 — P/D Disaggregation Feasibility on CPU`**](./T08-pd-disaggregation-feasibility.md)
