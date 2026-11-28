# Troubleshooting & Operational Runbook: `llm-d-gke-cpu-lab`

This guide catalogs the concrete engineering issues encountered during the design, implementation, and audit of `llm-d-gke-cpu-lab`, along with their symptoms, root causes, diagnostic commands, and verified resolutions.

---

## 1. Cold-Start Torch/OneDNN Decode JIT Compilation Delay (`~85–95s` First Request)

### Symptoms
- A newly started vLLM CPU Pod (`docker.io/vllm/vllm-openai-cpu:v0.31.0`) passes its `/v1/models` `startupProbe` and `readinessProbe` within `~35–45s` and is marked `1/1 Ready` by Kubernetes.
- However, the **very first** `/v1/chat/completions` or `/v1/completions` request sent to that Pod takes `85–95 seconds` to generate its second token (often timing out a default `30s` or `60s` HTTP client), while all subsequent requests complete with **`~0.62s` TTFT** and **`24.6 ms/token` ITL (`40.48 tok/s`)**.

### Root Cause
As documented in [`T14`](../tests/T14-placement-capacity-and-hpa.md), `httpGet /v1/models:8000` returns `HTTP 200` as soon as the FastAPI server loads model weights into RAM, **before** vLLM CPU executes its first decode forward pass. On the first token generation, PyTorch (`torch.compile`) and Intel OneDNN compile optimized C++ AVX-512/AMX kernels in-memory, which takes `~85–95 seconds` on 6 vCPUs.

### Resolution
1. **In Test Harnesses**: [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py) executes `warmup_ready_pods()` (`max_tokens: 4`, `timeout: 240s`) against any newly started Pod (`vllm:request_success_total < 1`) before recording latency measurements.
2. **In Production Deployments**: Replace the `httpGet /v1/models` `startupProbe` in [`deploy/model-server/base/decode-deployment.yaml`](../../deploy/model-server/base/decode-deployment.yaml) with an `exec` `startupProbe` that sends a 2-token local `/v1/chat/completions` warmup request before marking the Pod Ready:
   ```yaml
   startupProbe:
     exec:
       command:
         - /bin/sh
         - -c
         - |
           curl -sf http://127.0.0.1:8000/v1/chat/completions \
             -H "Content-Type: application/json" \
             -d '{"model":"Qwen/Qwen2.5-0.5B-Instruct","messages":[{"role":"user","content":"warmup"}],"max_tokens":2}' >/dev/null
     initialDelaySeconds: 30
     periodSeconds: 15
     timeoutSeconds: 120
     failureThreshold: 20
   ```

---

## 2. Rolling Update Stalls at `replicas: 3` (`0/2 nodes are available: 1 Insufficient cpu`)

### Symptoms
- Scaling `experimental-small-vllm-decode` from `2` to `3` replicas succeeds (`3/3 Ready`).
- However, triggering a rolling update (`kubectl rollout restart` or image/env change) while at `replicas: 3` causes the newly created 4th Pod to remain stuck in `Pending`:
  ```text
  Warning  FailedScheduling  default-scheduler  0/2 nodes are available: 1 Insufficient cpu, 1 node(s) didn't match Pod's node affinity/selector.
  ```

### Root Cause
As proven empirically in [`T14`](../tests/T14-placement-capacity-and-hpa.md):
- The single `c3-standard-22` node has **`21,875m`** allocatable CPU.
- System DaemonSets consume **`740m`**, leaving **`21,135m`** for vLLM decode Pods (`6,000m` request per Pod).
- At `replicas: 3`, total CPU requested is `740m + 18,000m = 18,740m`, leaving only **`3,135m` free**.
- Because the Deployment uses `rollingUpdate: {maxSurge: 1, maxUnavailable: 0}`, Kubernetes attempts to schedule a **4th surge Pod (`6,000m`)** before terminating any of the 3 running Pods, resulting in a `2,865m` CPU shortfall (`24,740m > 21,875m`).

### Resolution
First, undo the stalled rollout if one is in progress:
```bash
kubectl rollout undo deployment/experimental-small-vllm-decode -n llm-d-cpu-lab
```
Then choose one of two explicit operational strategies:
- **Option A (Keep Zero Unavailability — Enable 2nd Node)**: Set `inference_max_nodes = 2` in [`infra/terraform/locals.tf`](../../infra/terraform/locals.tf) so GKE Cluster Autoscaler can provision a 2nd `c3-standard-22` node during surge rollouts.
- **Option B (Stay on 1 Node)**: Perform rolling updates at steady-state `replicas: 2` (where the 3rd surge Pod fits cleanly within `18,740m / 21,875m`, verified in [`T07`](../tests/T07-scaling-and-recovery.md)), or explicitly set `maxSurge: 0, maxUnavailable: 1` when running permanently at `replicas: 3` on a single node.

---

## 3. CPU Prefix-Cache Affinity Filter Never Spills Load (`peakPrefillThroughput` Too High)

### Symptoms
- Using upstream default EPP configuration, `prefix-cache-affinity-filter` sends 100% of requests to a single replica even under heavy prefill load because it assumes H100 GPU prefill speeds (`peakPrefillThroughput: 15928` tokens/sec).

### Root Cause
`prefix-cache-affinity-filter` estimates queue wait time on a cached replica by dividing in-flight prefill tokens by `peakPrefillThroughput`. With the GPU default (`15,928` tok/s), a 1,000-token CPU prefill looks like it will take `62ms` instead of `~2.5s`.

### Resolution
Pass [`deploy/llm-d/cpu-overlays/experimental-small-router.values.yaml`](../../deploy/llm-d/cpu-overlays/experimental-small-router.values.yaml) (done automatically by [`scripts/deploy-llm-d.sh`](../../scripts/deploy-llm-d.sh) when `DEPLOYMENT_PROFILE=experimental-small`), which calibrates `peakPrefillThroughput: 350` tok/s for 6-vCPU Sapphire Rapids replicas.

---

## 4. `kubectl port-forward svc/...` Pins All Requests to One Pod (`0 / 10` Split)

### Symptoms
- Sending 10 sequential requests through `kubectl port-forward svc/experimental-small-vllm-vllm-basic-service 8000:8000` results in all 10 requests hitting a single Pod (`0.0 / 10.0` split in [`T02`](../tests/T02-epp-routing-and-failover.md)), even though `2` Pods are `Ready`.

### Root Cause
`kubectl port-forward svc/<name>` resolves a single backing Pod at tunnel creation time and forwards all TCP connections over that stream to that single Pod. Furthermore, standard Kubernetes `ClusterIP` Services load-balance at Layer 4 (per TCP connection) rather than per HTTP request.

### Resolution
- **For Intelligent L7 Routing**: Route through `svc/llm-d-router-epp:80` (Standalone Envoy + EPP), which performs L7 **per-request** routing via `ext_proc` (`4.0 / 6.0` split in `T02`).
- **For L4 Round-Robin Baselines (`T11`)**: Open individual port-forwards to each backing Pod (`pod[0]` and `pod[1]`) and alternate across them (`urls[req_idx % len(urls)]`) to accurately model per-request L4 round-robin (`6.0 / 6.0` split in [`T11`](../tests/T11-cache-routing-ablation.md)).

---

## 5. Precise Prefix-Cache Producer Not Receiving ZMQ KV-Events or Render Tokenization

### Symptoms
- `precise-prefix-cache` mode is deployed, yet `llm_d_epp_kv_cache_events_active_subscribers` is `0` or `llm_d_epp_token_producer_render_request_total` does not increment.

### Root Cause
Any of four configuration mismatches between vLLM (`v0.31.0`) and EPP (`v1.0.0`) will prevent Precise Prefix-Cache routing:
1. **Missing `--enable-scale-out` on vLLM**: Required in `vllm-openai-cpu:v0.31.0` to expose `POST /v1/completions/render` and `/v1/chat/completions/render`.
2. **Block Size Mismatch**: vLLM's `--block-size 64` must match EPP's `blockSizeTokens: 64`.
3. **ZMQ Port / Discovery Mismatch**: vLLM's `--kv-events-config` binds `"endpoint":"tcp://*:5556"` and `"replay_endpoint":"tcp://*:5559"`; EPP's `kvEventsConfig` must set `discoverPods: true`, `port: 5556`, and `topicFilter: "kv@"`.
4. **Network / Firewall Rules**: Internal VPC firewall must allow TCP `5556` and `5559` between `system-pool` and `cpu-inference-pool`.

### Resolution
Verify settings in [`deploy/model-server/overlays/experimental-small/patch-vllm.yaml`](../../deploy/model-server/overlays/experimental-small/patch-vllm.yaml) and [`deploy/llm-d/precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml), and inspect EPP logs:
```bash
kubectl logs -n llm-d-cpu-lab deploy/llm-d-router-epp -c epp --tail=100
```

---

## 6. `InferenceObjective` Shows Blank `INFERENCE POOLS` Column

### Symptoms
- Running `kubectl get inferenceobjective -n llm-d-cpu-lab` shows an empty `INFERENCE POOLS` column and priority bands (`100`, `0`, `-10`) are not matched by EPP.

### Root Cause
Using the deprecated `llm-d.ai/v1alpha2` schema (`spec.poolRef`) instead of `llm-d.ai/v1` (`spec.poolRefs`) and missing the `x-llm-d-inference-objective` request header.

### Resolution
Use `apiVersion: llm-d.ai/v1` with `spec.poolRefs: [{name: llm-d-router}]` as configured in [`deploy/llm-d/objectives.yaml`](../../deploy/llm-d/objectives.yaml), and pass `-H "x-llm-d-inference-objective: premium-traffic"` on client requests.

---

## 7. Scraping EPP `:9090/metrics` Returns `401 Unauthorized`

### Symptoms
- `curl http://localhost:9090/metrics` against `llm-d-router-epp` fails with `401 Unauthorized` or `403 Forbidden`.

### Root Cause
`llm-d-router-endpoint-picker:v1.0.0` protects `:9090/metrics` with Kubernetes `TokenReview` / `SubjectAccessReview` authentication.

### Resolution
Ensure [`deploy/llm-d/rbac-metrics-reader.yaml`](../../deploy/llm-d/rbac-metrics-reader.yaml) is applied, and pass a valid ServiceAccount Bearer token:
```bash
TOKEN="$(kubectl create token default -n llm-d-cpu-lab)"
curl -sk -H "Authorization: Bearer ${TOKEN}" http://127.0.0.1:9090/metrics
```

---

## 8. Prefill/Decode (P/D) Disaggregation on CPU (`NOT_SUPPORTED` in `T08`)

### Symptoms
- Attempting to configure disaggregated KV transfer (`NixlConnector`, `PyNcclConnector`, `MooncakeConnector`, `LMCacheConnectorV1`) in `docker.io/vllm/vllm-openai-cpu:v0.31.0` fails with `ModuleNotFoundError: No module named 'nixl'` / `'ucx'` / `'mooncake'` / `'lmcache'`.

### Root Cause
As verified in [`T08`](../tests/T08-pd-disaggregation-feasibility.md), while the `llm-d` EPP P/D scheduling plugins (`always-disagg-pd-decider`, `disagg-profile-handler`, `prefill-filter`, `decode-filter`) load and run cleanly on CPU (`control_plane_pd_scheduling_status: PASS`), the upstream `vllm-openai-cpu:v0.31.0` container image does not bundle NIXL/UCX/Mooncake/LMCache transport backends (`data_plane_kv_transfer_status: NOT_SUPPORTED`).

### Resolution
Use co-located prefill+decode replicas with Approximate (`ROUTER_MODE=optimized-baseline`) or Precise (`ROUTER_MODE=precise-prefix-cache`) prefix-cache routing on CPU-only clusters.
