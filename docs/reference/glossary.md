# Technical Glossary: `llm-d-gke-cpu-lab`

This glossary defines the distributed systems, Kubernetes networking, LLM inference, and CPU microarchitecture terminology used throughout the `llm-d-gke-cpu-lab` documentation and test suite.

---

## A–E

### **AMX (Advanced Matrix Extensions)**
An instruction set extension introduced in 4th Gen Intel Xeon Scalable processors (**Sapphire Rapids**, used by GCP `c3-standard-*` and `c3-highcpu-*` VMs). AMX provides dedicated 2D tile registers (`TMM0`–`TMM7`) and a Tile Matrix Multiply (`TMUL`) accelerator unit that executes `bfloat16` (`amx_bf16`) and `int8` (`amx_int8`) matrix multiplications at up to `8x–16x` the throughput of scalar AVX-512 instructions.

### **Approximate Prefix-Cache Producer (`approx-prefix-cache-producer`)**
An `llm-d` Endpoint Picker (EPP) producer plugin configured in [`deploy/llm-d/router-values.yaml`](../../deploy/llm-d/router-values.yaml) that estimates KV-cache locality in-memory from recent routing history without querying the model server or subscribing to ZeroMQ cache events. Validated in [`T03`](../tests/T03-approximate-prefix-cache-routing.md) (`97.62%` warm-only hit rate) and [`T11`](../tests/T11-cache-routing-ablation.md) (`72.62%` overall hit rate vs `48.41%` L4 round-robin baseline).

### **AVX-512 (`VNNI` / `BF16`)**
512-bit SIMD vector instruction set extensions on modern x86_64 CPUs used by PyTorch and OneDNN inside the vLLM CPU backend for vector attention, RoPE positional embeddings, RMSNorm, and SiLU activations.

### **`bfloat16` (Brain Floating Point 16-bit)**
A 16-bit floating-point format with the same dynamic range (`8` exponent bits) as IEEE 754 `float32` (`fp32`) and `7` mantissa bits. In this lab, `Qwen/Qwen2.5-0.5B-Instruct` runs with `--dtype bfloat16`, halving weight memory footprint (`~1.0 GB`) and unlocking Intel AMX (`amx_bf16`) hardware acceleration.

### **Block Hash (`xxh64` / KV Block Hash)**
A 64-bit hash digest computed over chained token blocks (`--block-size 64`, `hashSeed: "42"`) in vLLM's PagedAttention prefix cache and EPP's `kvBlockIndex`. Broadcast over ZeroMQ (`port 5556`) in `BlockStored` and `BlockRemoved` events.

### **`c3-standard-22`**
A Google Compute Engine machine type powered by 4th Gen Intel Xeon Scalable processors (Sapphire Rapids) providing `22` vCPUs (`21,875m` Kubernetes allocatable CPU) and `88 GiB` of DDR5 memory. Used as the dedicated `cpu-inference-pool` node in the `experimental-small` profile.

### **Continuous Batching**
An iteration-level scheduling technique implemented in vLLM where new requests can join an active decoding batch and completed requests can exit at every forward pass step, rather than waiting for all sequences in a static batch to finish.

### **Decode Phase**
The second phase of autoregressive LLM inference, where the model generates output tokens one at a time (`1` token per forward pass) conditioned on the previously computed KV cache. On both GPUs and CPUs, the decode phase is **memory-bandwidth-bound** because model weights must be streamed from memory for each step. Measured at **`24.6 ms/token` (`40.48 tok/s` decode throughput)** on a single stream in [`T01`](../tests/T01-model-serving.md), scaling to **`224.65 ± 11.14 tok/s`** at concurrency `16` across 2 replicas in [`T05`](../tests/T05-load-and-concurrency.md).

### **EPP (Endpoint Picker)**
The Go control-plane component (`llm-d-router-epp`, image `ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0`) that implements Envoy's gRPC External Processing (`ext_proc`) protocol on port `9002`. For every `/v1/chat/completions` or `/v1/completions` request, EPP runs configured producer/filter/scorer plugins (`approx-prefix-cache-producer`, `precise-prefix-cache-producer`, `inflight-load-producer`, `prefix-cache-affinity-filter`, `token-load-scorer`), enforces `flowControl` queues, and returns the winning Pod's `ip:port` to Envoy.

### **`ext_proc` (Envoy External Processing Filter)**
An Envoy HTTP filter (`envoy.filters.http.ext_proc`) that pauses HTTP request/response processing and streams headers and bodies over a bidirectional gRPC channel (`localhost:9002`) to the `llm-d` EPP container, allowing dynamic upstream endpoint selection and response header injection (`x-went-into-resp-headers: true`).

---

## F–L

### **Flow Control (`flowControl`)**
The admission-control and priority-queueing subsystem inside the `llm-d` EPP ([`deploy/llm-d/flow-control-values.yaml`](../../deploy/llm-d/flow-control-values.yaml)). Using `concurrency-detector` (`maxConcurrency: 2`, `headroom: 0.0`), it tracks active in-flight requests per backend replica, buffers excess requests in priority-tiered queues (`InferenceObjective.spec.priority`), and immediately sheds excess load (`HTTP 429 Too Many Requests`, `x-llm-d-request-dropped-reason: rejected-saturated`) when queue capacity (`maxRequests`) is exceeded. Validated in [`T06`](../tests/T06-flow-control-ab.md) and [`T12`](../tests/T12-overload-and-recovery.md).

### **GAIE (Gateway API Inference Extension)**
The official Kubernetes SIG Network extension (`inference.networking.k8s.io/v1`, version `v1.6.2`) that defines the **`InferencePool`** custom resource for grouping model-server Pods and delegating endpoint selection to an Endpoint Picker (`epp`).

### **GKE Managed Prometheus (GMP)**
Google Kubernetes Engine's managed Prometheus collection pipeline (`gmp-system` DaemonSets) that scrapes Pods matched by `PodMonitoring` CRDs (`monitoring.googleapis.com/v1`) and ingests metrics into Google Cloud Monitoring under `prometheus.googleapis.com/<metric>/gauge|counter|histogram`. Validated in [`T10`](../tests/T10-monitoring-and-telemetry.md).

### **HPA (`HorizontalPodAutoscaler`)**
The Kubernetes controller (`autoscaling/v2`) that scales a Deployment's replica count based on observed metrics. In this lab, [`hpa-optional.yaml`](../../deploy/model-server/overlays/experimental-small/hpa-optional.yaml) scales `experimental-small-vllm-decode` between `minReplicas: 2` and `maxReplicas: 3` at `75%` CPU utilization. Live-verified (`2 -> 3 -> 2`) in [`T14`](../tests/T14-placement-capacity-and-hpa.md).

### **`InferenceObjective` (`llm-d.ai/v1`)**
An `llm-d` custom resource ([`deploy/llm-d/objectives.yaml`](../../deploy/llm-d/objectives.yaml)) that binds to an `InferencePool` (`spec.poolRefs: [{name: llm-d-router}]`) and defines an integer `priority` band (`premium-traffic: 100`, `standard-traffic: 0`, `best-effort-traffic: -10`) referenced by clients via the `x-llm-d-inference-objective` HTTP header.

### **`InferencePool` (`inference.networking.k8s.io/v1`)**
A GAIE custom resource (`InferencePool/llm-d-router`) that groups model-serving Pods via a label selector (`llm-d.ai/guide: optimized-baseline`), specifies `targetPorts: [{number: 8000}]`, and binds an `endpointPickerRef` (`llm-d-router-epp:9002`).

### **ITL (Inter-Token Latency) / TPOT (Time Per Output Token)**
The average latency between consecutive generated tokens during the streaming decode phase after the first token has been emitted:
$$\text{ITL} = \frac{T_{\text{last}} - \text{TTFT}}{N_{\text{chunks}} - 1}$$
Measured at **`24.6 ms/token` (`40.48 tok/s`)** on a single stream in [`T01`](../tests/T01-model-serving.md).

### **KV Cache (Key-Value Cache)**
The per-layer attention Key ($K$) and Value ($V$) tensors cached in RAM (`VLLM_CPU_KVCACHE_SPACE=4` GiB per Pod in `experimental-small`) for all previously processed tokens in a sequence so that subsequent autoregressive steps only compute attention projections for the newest token ($O(N)$ instead of $O(N^2)$ per step).

### **`KVEvents` (vLLM ZeroMQ KV-Cache Event Stream)**
Real-time msgpack-encoded events (`BlockStored`, `BlockRemoved`, `AllBlocksCleared`) published by vLLM over a ZeroMQ `PUB` socket (`tcp://*:5556`) with replay over a `ROUTER` socket (`tcp://*:5559`) whenever 64-token PagedAttention prefix-cache blocks are allocated or evicted. Consumed by EPP's `precise-prefix-cache-producer`.

### **Load Shedding**
The deliberate, fast rejection (`HTTP 429 Too Many Requests`) of excess incoming traffic when backend capacity and bounded priority queues are full, preserving latency and stability for admitted requests. Demonstrated in [`T06`](../tests/T06-flow-control-ab.md) and [`T12`](../tests/T12-overload-and-recovery.md).

---

## M–Z

### **`maxSurge`**
A Kubernetes Deployment `rollingUpdate` parameter specifying how many extra Pods can be created above the desired `replicas` count during a rollout. In [`T14`](../tests/T14-placement-capacity-and-hpa.md), we proved that at `replicas: 3` (`18,740m` CPU requested on a `21,875m` node), `maxSurge: 1` creates a 4th Pod (`+6,000m -> 24,740m`) that stalls in `Pending (1 Insufficient cpu)`.

### **NIXL (NVIDIA Inference Xfer Library)**
A high-speed point-to-point tensor transfer library used by vLLM's `NixlConnector` for Prefill/Decode (P/D) KV-cache disaggregation over RDMA / NVLink. As proven in [`T08`](../tests/T08-pd-disaggregation-feasibility.md), `docker.io/vllm/vllm-openai-cpu:v0.31.0` does not bundle `nixl`, `ucx`, `mooncake`, or `lmcache` transport libraries (`status: NOT_SUPPORTED`).

### **`OMP_NUM_THREADS`**
The OpenMP environment variable controlling how many CPU threads PyTorch/OneDNN spawn per operator kernel. Configured to `OMP_NUM_THREADS=6` inside each `6`-vCPU vLLM container ([`patch-vllm.yaml`](../../deploy/model-server/overlays/experimental-small/patch-vllm.yaml)).

### **PagedAttention**
vLLM's memory management algorithm that partitions the KV cache into fixed-size blocks (`64` tokens per block in this lab) mapped via a logical-to-physical block table, eliminating external memory fragmentation and enabling content-addressed **Prefix Caching**.

### **P/D Disaggregation (Prefill/Decode Disaggregation)**
An inference architecture that separates the compute-bound **Prefill** phase onto dedicated prefill instances and transfers the resulting KV-cache tensors to dedicated memory-bandwidth-bound **Decode** instances. Evaluated in [`T08`](../tests/T08-pd-disaggregation-feasibility.md): the EPP P/D control-plane plugins load on CPU (`PASS`), while the vLLM CPU data-plane lacks KV-transfer libraries (`NOT_SUPPORTED`).

### **Precise Prefix-Cache Producer (`precise-prefix-cache-producer`)**
An EPP plugin ([`deploy/llm-d/precise-prefix-cache-values.yaml`](../../deploy/llm-d/precise-prefix-cache-values.yaml)) that maintains an exact, real-time index (`kvBlockIndex`) of each vLLM Pod's KV-cache block table by subscribing to vLLM's ZeroMQ `KVEvents` stream (`:5556` / `:5559`, `discoverPods: true`) and tokenizing incoming prompts via `token-producer` (`POST /v1/*/render`, `blockSizeTokens: 64`). Validated in [`T04`](../tests/T04-precise-prefix-cache-routing.md) (`+1,088` predicted == `+1,088` actual vLLM token hits per warm request) and [`T11`](../tests/T11-cache-routing-ablation.md).

### **Prefill Phase**
The first phase of LLM inference, where all tokens of the user's input prompt are processed in parallel to populate the initial KV cache and emit the first output token. Prefill is **compute-bound** and benefits directly from prefix caching and Intel AMX BF16 acceleration.

### **Prefix-Cache Affinity Filter (`prefix-cache-affinity-filter`)**
An EPP filter plugin that routes requests to a sticky replica holding cached prefix tokens unless the estimated wait time exceeds the tolerable threshold (`peakPrefillThroughput: 350` tok/s in [`experimental-small-router.values.yaml`](../../deploy/llm-d/cpu-overlays/experimental-small-router.values.yaml), calibrated down from the `15,928` tok/s H100 GPU default).

### **TTFT (Time To First Token)**
The elapsed time from when a client sends an HTTP inference request until the first SSE token chunk (`data: ...`) arrives. In this lab, a `~1,050`-token cold prompt has a `0.7956s` TTFT, which drops to **`0.6231s` (`1.28x` speedup)** on a warm prefix-cache hit (`T03`).

### **vLLM (`v0.31.0` CPU Backend)**
The open-source LLM serving engine running in this lab (`docker.io/vllm/vllm-openai-cpu:v0.31.0`), compiled with Intel OneDNN and PyTorch AVX-512/AMX kernels for x86_64 CPU execution.

### **Workload Identity**
GKE's identity federation mechanism (`<project_id>.svc.id.goog`) that binds Kubernetes ServiceAccounts to IAM roles without static JSON service account keys.

### **ZeroMQ (`ZMQ PUB/SUB` & `DEALER/ROUTER`)**
A high-performance asynchronous messaging library over TCP. In this lab, each vLLM Pod (with `--enable-scale-out`) binds a ZeroMQ `PUB` socket on `tcp://*:5556` and a `ROUTER` replay socket on `tcp://*:5559`, and the `llm-d-router-epp` Pod connects outbound (`discoverPods: true`) to receive real-time KV-cache block events.
