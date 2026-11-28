# Chapter 04 — Standalone Router: Envoy Proxy & Endpoint Picker (EPP)

This chapter examines the internal architecture of the `llm-d` Standalone Router (`llm-d-router-epp`), explaining how Envoy Proxy and the Endpoint Picker (EPP) divide responsibilities inside a two-container Pod, how gRPC External Processing (`ext_proc`) steers requests to specific Pod IPs, how endpoint discovery and failover work (`T02`), and why standard Kubernetes Service forwarding behaves differently (`T02` vs. `T11`).

---

## 1. What the `llm-d` Standalone Router Does

In the upstream `llm-d` `v1.0.0` ecosystem, there are two ways to deploy the inference routing layer:
1. **Gateway Controller Mode (`llm-d-router-gateway`)**: Relies on an external Kubernetes Gateway API controller (such as GKE's `gke-l7-rilb` internal Application Load Balancer) to run Envoy in the cloud provider's managed proxy tier and call EPP over gRPC.
2. **Standalone Mode (`llm-d-router-standalone`, used in this lab)**: Packages a self-contained **Envoy proxy sidecar** and the **Endpoint Picker (`epp`)** inside the same Kubernetes Pod (`Deployment/llm-d-router-epp`).

We selected **Standalone Mode** (`oci://ghcr.io/llm-d/charts/llm-d-router-standalone:v1.0.0`) as our primary architecture because:
- It requires **zero external Google Cloud load-balancing resources** outside Terraform state (verified in [`T09`](../tests/T09-infrastructure-consistency.md): `0` unmanaged forwarding rules, backend services, or health checks).
- Every Envoy filter, `ext_proc` stream, and EPP plugin runs inside our cluster namespace (`llm-d-cpu-lab`) on `system-pool`, making logs, metrics, and packet flows 100% inspectable with standard `kubectl` tools.

---

## 2. Distinct Responsibilities: Envoy vs. EPP

Inside `pod/llm-d-router-epp-...`, two containers share the Pod's network namespace (`127.0.0.1`):

```mermaid
flowchart TB
  subgraph RouterPod["Pod: llm-d-router-epp (Node: e2-standard-4 system-pool)"]
    subgraph EnvoyContainer["Container 1: envoy-proxy (envoy:distroless-v1.33.2)"]
      Listener["HTTP Listener :8081<br/>(Exposed via Service/llm-d-router-epp :80)"]
      ExtProcFilter["HTTP Filter: envoy.filters.http.ext_proc<br/>(Buffers RequestBody, Streams ResponseHeaders)"]
      UpstreamCluster["Dynamic Endpoint Forwarding<br/>(Routes to EPP-selected Pod IP :8000)"]
      Listener --> ExtProcFilter --> UpstreamCluster
    end

    subgraph EPPContainer["Container 2: epp (llm-d-router-endpoint-picker:v1.0.0)"]
      GrpcServer["gRPC ext_proc Server (:9002)"]
      K8sWatcher["Kubernetes Informer:<br/>Watches InferencePool, InferenceObjective, Pods"]
      Plugins["Plugin Pipeline:<br/>- Prefix-Cache Producer (Approx or Precise)<br/>- Inflight Load Producer<br/>- Prefix-Cache Affinity Filter<br/>- Token Load Scorer<br/>- Flow Control & Priority Bands"]
      MetricsServer["Authenticated Prometheus Server (:9090/metrics)"]
      K8sWatcher --> Plugins
      GrpcServer <--> Plugins
      Plugins --> MetricsServer
    end
  end

  ExtProcFilter <-->|"gRPC over loopback (127.0.0.1:9002)"| GrpcServer
```

| Responsibility | Envoy Proxy (`envoy-proxy` container) | Endpoint Picker (`epp` container) |
|---|---|---|
| **Image & Digest** | `docker.io/envoyproxy/envoy:distroless-v1.33.2` (`sha256:949bbefd...`) | `ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0` (`sha256:dc27869a...`) |
| **Resource Requests / Limits (`experimental-small`)** | `500m` CPU / `1Gi` RAM request (`2` CPU / `4Gi` limit) via [`experimental-small-router.values.yaml`](../../deploy/llm-d/cpu-overlays/experimental-small-router.values.yaml) | `500m` CPU / `1Gi` RAM request (`2` CPU / `4Gi` limit) |
| **Network Protocol Role** | High-performance L7 HTTP/1.1 & HTTP/2 proxy; terminates client connections on `:8081`, manages upstream TCP connection pools to vLLM Pods, streams SSE chunks. | Control-plane decision engine; implements Envoy's `ExternalProcessor` gRPC service on `:9002`. Never proxies the raw SSE token stream directly to the client. |
| **Kubernetes Awareness** | None directly (receives target destination Pod IP:Port per request from EPP). | Watches Kubernetes `InferencePool` (`llm-d-router`), `InferenceObjective`, and model-server `Pod` objects via the Kubernetes API. |
| **Failure Mode** | Configured with `failureMode: "FailOpen"` in [`base.values.yaml`](../../deploy/llm-d/base.values.yaml#L22) so Envoy can still forward if `ext_proc` is bypassed, though normal operation always routes through EPP. | Stateless with respect to persistent storage; reconstructs endpoint state and ZMQ KV subscriptions automatically upon restart ([`T13`](../tests/T13-endpoint-and-protocol-resilience.md)). |

---

## 3. How gRPC `ext_proc` Participates in Request Processing

Envoy's **External Processing (`ext_proc`)** filter allows an external gRPC service (`epp`) to inspect and mutate HTTP requests and responses at four lifecycle points:
1. **`request_headers`**: EPP inspects incoming headers such as `x-llm-d-inference-objective` and `x-llm-d-inference-fairness-id`.
2. **`request_body`**: Because the target model name and prompt text live inside the JSON body of `POST /v1/chat/completions`, Envoy buffers the request body and passes it to EPP. EPP parses `model`, `messages`/`prompt`, and `max_tokens`, runs its prefix-cache and load-scoring pipeline, and returns a header/metadata mutation instructing Envoy which upstream vLLM Pod IP (`<POD_IP>:8000`) to dial.
3. **`response_headers`**: When the chosen vLLM Pod responds with `HTTP 200 OK`, Envoy notifies EPP. EPP injects the verification header **`x-went-into-resp-headers: true`** into the response headers returned to the client.
4. **`response_body` / stream completion**: When the SSE stream completes (`[DONE]`) or aborts, EPP decrements its in-flight request and token counters for that replica.

In [`T02-epp-routing.json`](../../artifacts/test-results/audit-2026-10-22/T02-epp-routing.json), we verified that:
- **`10 / 10` requests** sent through `Service/llm-d-router-epp:80` returned `x-went-into-resp-headers: true` (`ext_proc_header_confirmed_count: 10`).
- **`0 / 10` requests** sent through the basic Kubernetes Service (`Service/experimental-small-vllm-vllm-basic-service:8000`) returned `x-went-into-resp-headers: true`.

---

## 4. Endpoint Discovery, Eligibility, and Failover (`T02` & `T13`)

### 4.1 How EPP Discovers Eligible Model Servers
In [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml#L36-L38), the Helm release configures:
```yaml
  modelServers:
    matchLabels:
      llm-d.ai/guide: "optimized-baseline"
```
This renders the `InferencePool` CRD (`llm-d-router`) with selector `llm-d.ai/guide: optimized-baseline` and target port `8000`.

For a vLLM Pod to be eligible to receive traffic from EPP (`llm_d_epp_ready_endpoints`), it must satisfy **three conditions simultaneously**:
1. Reside in namespace `llm-d-cpu-lab`.
2. Carry the label `llm-d.ai/guide: optimized-baseline`.
3. Have Kubernetes Pod condition `Ready == True` (meaning its `startupProbe` and `readinessProbe` on `GET /v1/models:8000` are passing).

### 4.2 Empirical Failover Proof (`T02`)
In [`T02`](../tests/T02-epp-routing-and-failover.md) ([`T02-epp-routing.json`](../../artifacts/test-results/audit-2026-10-22/T02-epp-routing.json)), we tested dynamic endpoint removal and recovery without stopping the vLLM process:
1. **Steady State (2 Replicas)**: Pods `87nlp` (`10.20.1.23`) and `vc7ns` (`10.20.1.24`) were both Ready (`llm_d_epp_ready_endpoints = 2.0`). Sending 10 unique requests through the router distributed **`4.0` requests to `87nlp` and `6.0` requests to `vc7ns`**.
2. **Label Removal (`kubectl label pod ... llm-d.ai/guide-`)**: Removing `llm-d.ai/guide` from `87nlp` caused EPP's Kubernetes informer to immediately drop `87nlp` from the `InferencePool` candidate set (`ready_endpoints_during_removal: 1.0`).
3. **Failover Verification**: We sent 4 inference requests through the router while `87nlp` was unlabeled. All `4/4` succeeded (`HTTP 200`), and per-pod Prometheus `vllm:request_success_total` deltas proved that **`87nlp` received `0.0` requests** while **`vc7ns` received `+4.0` requests**.
4. **Label Restoration**: Re-applying `llm-d.ai/guide=optimized-baseline` to `87nlp` immediately restored `ready_endpoints_after_restore: 2.0`.

### 4.3 Router Restart Resilience (`T13`)
In [`T13`](../tests/T13-endpoint-and-protocol-resilience.md) ([`T13-endpoint-protocol-resilience.json`](../../artifacts/test-results/audit-2026-10-22/T13-endpoint-protocol-resilience.json)), we executed `kubectl rollout restart deploy/llm-d-router-epp -n llm-d-cpu-lab`. Once the replacement router Pod became Ready, EPP automatically re-discovered both vLLM endpoints (`epp_ready_endpoints_after_restart: 2.0`) and served post-restart traffic with **`0.6171s` TTFT**.

---

## 5. Basic Kubernetes Service vs. `llm-d` Inference-Aware Routing (`T02` vs. `T11`)

A subtle but critical networking lesson emerged during our audit of `T02` and `T11`:

### Why `T02` Showed a `10 / 0` Split on the Basic Kubernetes Service
In `T02`, we compared `10` requests via `svc/llm-d-router-epp:80` (`4 / 6` split across pods) against `10` requests via `kubectl port-forward svc/experimental-small-vllm-vllm-basic-service 8000` (`10 / 0` split—all 10 requests landed on `87nlp`).
- **Why?** When you run `kubectl port-forward svc/<service-name>`, the `kubectl` client resolves the Service's pod selector **once** via the Kubernetes API and opens a SPDY/WebSocket port-forward tunnel directly to **a single backing Pod** (`87nlp`). Even inside the cluster, standard `kube-proxy` (`iptables`/`IPVS`) performs **Layer-4 connection-level** load balancing: if an HTTP client reuses a keep-alive TCP connection, all HTTP requests on that connection hit the same Pod.
- By contrast, when you port-forward to `svc/llm-d-router-epp:80`, the tunnel terminates at **Envoy**, and Envoy maintains its own upstream connection pool to **all** vLLM Pod IPs, switching target Pod IPs on **every individual HTTP request** (`Layer 7`) as directed by EPP.

### How `T11` Emulated Fair L4 Round-Robin Across Endpoints
To ensure our 3-way cache-routing ablation study in [`T11`](../tests/T11-cache-routing-ablation.md) did not artificially penalize the baseline due to `kubectl port-forward` single-pod pinning, Arm 1 (`basic_k8s_service`) opened **two separate port-forward tunnels** (one to `pod[0]` and one to `pod[1]`) and alternated requests (`req_idx % 2`), producing an exact **`6.0 / 6.0` pod split**. Even with perfect 50/50 request distribution, cache-unaware round-robin achieved only a **`48.41%` prefix-cache hit rate** compared to **`72.62%`** for `llm-d` Approximate routing and **`72.51%`** for `llm-d` Precise routing.

---

**Previous Chapter**: [**Chapter 03 — End-to-End Request Lifecycle**](./03-request-lifecycle.md)  
**Next Chapter**: [**Chapter 05 — `InferencePool`, `InferenceObjective`, and CPU Routing Calibration**](./05-inference-pools-objectives-and-routing.md)
