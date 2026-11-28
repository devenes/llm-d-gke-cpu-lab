# Chapter 02 — Platform Architecture on Google Kubernetes Engine

This chapter explains the complete cloud and Kubernetes architecture of the `llm-d-gke-cpu-lab` environment, from the 24 Google Cloud resources managed by Terraform down to the Kubernetes node pools, Pods, Services, probes, and telemetry pipelines.

---

## 1. Google Cloud Infrastructure Provisioned by Terraform

All Google Cloud infrastructure is declared in [`infra/terraform/`](../../infra/terraform/main.tf) (`region: us-west4`, `zone: us-west4-a`).

As verified in [`T09-consistency-safety.json`](../../artifacts/test-results/gap-closure-2026-10-23/T09-consistency-safety.json), the Terraform state manages **24 resources** across six logical layers:

| Layer | Terraform Source File | Resources Created (`24` Total) | Purpose |
|---|---|---|---|
| **1. Project APIs** | [`infra/terraform/apis.tf`](../../infra/terraform/apis.tf) | `8x google_project_service.apis` (`compute`, `container`, `iam`, `logging`, `monitoring`, `cloudresourcemanager`, `cloudquotas`, `networkservices`) | Enables required GCP APIs with `disable_on_destroy = false` so shared project APIs are not disrupted on teardown. |
| **2. Networking** | [`infra/terraform/network.tf`](../../infra/terraform/network.tf) | `google_compute_network.vpc` (`llm-d-cpu-lab-vpc`), `google_compute_subnetwork.nodes` (`llm-d-cpu-lab-nodes`), `google_compute_router.router` (`llm-d-cpu-lab-router`), `google_compute_router_nat.nat` (`llm-d-cpu-lab-nat`), `google_compute_firewall.allow_internal` (`llm-d-cpu-lab-allow-internal`) | Provides isolated VPC-native IP allocation for nodes (`10.10.0.0/24`), pods (`10.20.0.0/16`), and services (`10.30.0.0/20`), outbound internet NAT for pulling container images and Hugging Face weights, and internal TCP/ICMP firewall rules (`ports 80, 5556, 5559, 5600, 8000, 8080, 8081, 8200, 9002, 9003, 9090`). |
| **3. Identity & IAM** | [`infra/terraform/iam.tf`](../../infra/terraform/iam.tf) | `google_service_account.gke_nodes` (`llm-d-cpu-lab-node-sa@<project_id>.iam.gserviceaccount.com`) + `6x google_project_iam_member.gke_node_roles` | Least-privilege dedicated GKE node service account with `logging.logWriter`, `monitoring.metricWriter`, `monitoring.viewer`, `stackdriver.resourceMetadata.writer`, `artifactregistry.reader`, and `container.defaultNodeServiceAccount`. |
| **4. GKE Control Plane** | [`infra/terraform/gke.tf`](../../infra/terraform/gke.tf) | `google_container_cluster.primary` (`llm-d-cpu-lab`, `v1.36.4-gke.1495002`) | Zonal GKE Standard cluster in `us-west4-a` with `VPC_NATIVE` networking, Workload Identity (`<project_id>.svc.id.goog`), Managed Service for Prometheus (`enabled = true`, `auto_monitoring_config.scope = "ALL"`), and `deletion_protection = false` for clean lab teardown. |
| **5. CPU Node Pools** | [`infra/terraform/node-pools.tf`](../../infra/terraform/node-pools.tf) | `google_container_node_pool.system_pool` (`system-pool`) + `google_container_node_pool.cpu_inference_pool` (`cpu-inference-pool`) | Two dedicated CPU-only node pools (`COS_CONTAINERD`, Shielded VM Secure Boot + Integrity Monitoring, `GKE_METADATA` server). |
| **6. Observability** | [`infra/terraform/monitoring.tf`](../../infra/terraform/monitoring.tf) | `google_monitoring_dashboard.llm_d_cpu_dashboard` | 10-widget Cloud Monitoring dashboard tracking container CPU/memory/restarts, EPP ready endpoints, ZMQ subscribers, request rates, vLLM TTFT p95, token throughput, prefix cache hits, queue depth, and flow-control saturation. |

> [!NOTE]
> **Optional Proxy-Only Subnet (`enable_optional_gateway_subnet = false`)**: [`infra/terraform/network.tf`](../../infra/terraform/network.tf#L30-L39) includes a conditional `google_compute_subnetwork.proxy_only` (`count = 0` by default) for optional GKE Gateway controller experiments ([`deploy/gateway/optional/`](../../deploy/gateway/optional/README.md)). Keeping it disabled by default ensures zero unmanaged GCP load-balancing resources exist outside Terraform state.

---

## 2. Full Infrastructure & Kubernetes Topology Diagram

```mermaid
flowchart TB
  subgraph GCP["Google Cloud Platform (Region: us-west4 / Zone: us-west4-a)"]
    subgraph VPC["VPC: llm-d-cpu-lab-vpc (VPC-Native Alias IP Routing)"]
      Subnet["Subnet: llm-d-cpu-lab-nodes<br/>Primary Nodes: 10.10.0.0/24<br/>Secondary Pods: 10.20.0.0/16<br/>Secondary Services: 10.30.0.0/20"]
      NAT["Cloud Router: llm-d-cpu-lab-router<br/>Cloud NAT: llm-d-cpu-lab-nat"]
      FW["Firewall: llm-d-cpu-lab-allow-internal<br/>(TCP 80, 5556, 5559, 8000, 8081, 9002, 9090)"]

      subgraph Cluster["GKE Standard Cluster: llm-d-cpu-lab (v1.36.4-gke.1495002)"]
        subgraph SysNode["Node Pool: system-pool<br/>Node: gke-llm-d-cpu-lab-system-pool-474f1281-ghxf<br/>e2-standard-4 (4 vCPU / 3,920m allocatable, 50GB pd-balanced)"]
          subgraph RouterPod["Deployment: llm-d-router-epp (1 Replica)"]
            Envoy["Container: envoy-proxy<br/>envoy:distroless-v1.33.2<br/>Port :8081"]
            EPP["Container: epp<br/>llm-d-router-endpoint-picker:v1.0.0<br/>ext_proc :9002 | metrics :9090"]
          end
        end

        subgraph InfNode["Node Pool: cpu-inference-pool<br/>Node: gke-llm-d-cpu-lab-cpu-inference-pool-b8d9470b-ghm4<br/>c3-standard-22 (22 vCPU / 21,875m allocatable, Intel Sapphire Rapids AMX, 100GB pd-balanced)"]
          Pod1["Pod 1: experimental-small-vllm-decode-...<br/>vllm-openai-cpu:v0.31.0 (Req: 6 CPU / 12Gi)<br/>HTTP :8000 | ZMQ PUB :5556 | ZMQ Replay :5559"]
          Pod2["Pod 2: experimental-small-vllm-decode-...<br/>vllm-openai-cpu:v0.31.0 (Req: 6 CPU / 12Gi)<br/>HTTP :8000 | ZMQ PUB :5556 | ZMQ Replay :5559"]
          HostCache[("HostPath Volume<br/>/var/cache/huggingface")]
        end

        subgraph Services["Kubernetes Services & CRDs (Namespace: llm-d-cpu-lab)"]
          SvcRouter["Service: llm-d-router-epp<br/>(ClusterIP :80->8081, :9002, :9090)"]
          SvcHeadless["Service: llm-d-router-epp-model-servers<br/>(ClusterIP: None, Headless :8000)"]
          SvcBasic["Service: experimental-small-vllm-vllm-basic-service<br/>(ClusterIP :8000)"]
          InfPool["InferencePool: llm-d-router<br/>(Selector: llm-d.ai/guide=optimized-baseline)"]
          InfObj["InferenceObjectives (v1):<br/>premium-traffic (100)<br/>standard-traffic (0)<br/>best-effort-traffic (-10)"]
        end
      end
    end

    GMP["Google Cloud Managed Service for Prometheus (GMP)<br/>+ Cloud Monitoring Dashboard (12 Active Metric Types)"]
  end

  SvcRouter --> Envoy
  Envoy <-->|"gRPC ext_proc (127.0.0.1:9002)"| EPP
  InfPool -.->|"Endpoint Discovery"| EPP
  InfObj -.->|"Priority Policies"| EPP
  SvcHeadless -.-> Pod1
  SvcHeadless -.-> Pod2
  SvcBasic -.-> Pod1
  SvcBasic -.-> Pod2
  Envoy -->|"Selected Pod IP :8000"| Pod1
  Envoy -->|"Selected Pod IP :8000"| Pod2
  EPP -.->|"ZMQ :5556/:5559 & POST :8000/v1/*/render"| Pod1
  EPP -.->|"ZMQ :5556/:5559 & POST :8000/v1/*/render"| Pod2
  Pod1 --- HostCache
  Pod2 --- HostCache
  GMP -.->|"Scrape :9090 & :8000"| Cluster
```

---

## 3. Why Two Node Pools? (`system-pool` vs. `cpu-inference-pool`)

A core architectural principle of this lab is isolating **control/routing infrastructure** from **compute-intensive CPU model inference**:

| Property | `system-pool` | `cpu-inference-pool` |
|---|---|---|
| **GCE Machine Type** | `e2-standard-4` (`4` vCPUs, `16` GB RAM) | `c3-standard-22` (`22` vCPUs, `88` GB RAM) |
| **CPU Microarchitecture** | Generic cost-effective x86_64 | **4th Gen Intel Xeon Scalable (Sapphire Rapids)** with hardware **Intel AMX** (`amx_bf16`, `amx_tile`, `amx_int8`) |
| **Kubernetes Allocatable CPU** | `3,920m` (`1,423m` requested, `2,497m` free) | **`21,875m`** (`12,740m` requested at 2 vLLM pods, `9,135m` free) |
| **Boot Disk** | `50` GB `pd-balanced` | `100` GB `pd-balanced` (hosts `/var/cache/huggingface` model weights) |
| **Node Labels** | `role=system`, `llm-d.ai/node-role=system`, `llm-d.ai/accelerator-type=cpu-only` | `role=cpu-inference`, `llm-d.ai/node-role=inference`, `llm-d.ai/cpu-family=intel-sapphire-rapids` |
| **Primary Workloads** | GKE system agents (`coredns`, `konnectivity`, `metrics-server`, `gmp-operator`) + **`llm-d-router-epp`** (`500m` CPU request for `epp` + `500m` for `envoy-proxy`) | **`experimental-small-vllm-decode`** replicas (`nodeSelector: { role: cpu-inference }`, `6,000m` CPU request per replica) + node DaemonSets (`740m` total) |

**Why this separation matters**:
When vLLM executes a prefill pass or concurrent decode batch, its OpenMP worker threads (`OMP_NUM_THREADS`) saturate the assigned CPU cores with dense AMX BF16 matrix instructions. Placing `llm-d-router-epp` on `system-pool` ensures that Envoy's HTTP handling, gRPC `ext_proc` scheduling, and ZMQ KV-event indexing never suffer CPU starvation or scheduling jitter from vLLM compute bursts.

---

## 4. Kubernetes Workloads, Services, and Resource Relationships

All application workloads run in the **`llm-d-cpu-lab`** namespace ([`deploy/namespaces/namespace.yaml`](../../deploy/namespaces/namespace.yaml)):

### 4.1 Model Server Deployment (`experimental-small-vllm-decode`)
- Built via Kustomize from [`deploy/model-server/base/`](../../deploy/model-server/base/decode-deployment.yaml) and [`deploy/model-server/overlays/experimental-small/`](../../deploy/model-server/overlays/experimental-small/kustomization.yaml).
- Applies `namePrefix: experimental-small-vllm-`, producing `Deployment/experimental-small-vllm-decode`, `ServiceAccount/experimental-small-vllm-sa`, and `Service/experimental-small-vllm-vllm-basic-service`.
- Injects common labels onto both the Deployment selector and Pod template:
  - `llm-d.ai/role: decode`
  - `llm-d.ai/inference-serving: "true"`
  - `llm-d.ai/guide: optimized-baseline`
  - `llm-d.ai/model: Qwen2.5-0.5B-Instruct`
  - `llm-d.ai/accelerator-variant: cpu`
  - `llm-d.ai/accelerator-vendor: intel`
  - `llm-d.ai/profile: experimental-small`
- Mounts a node-local `hostPath` volume (`/var/cache/huggingface`) so that when new replicas start or roll over on the `c3-standard-22` node, they reuse already-downloaded Hugging Face model weights from disk instead of re-downloading from the internet.

### 4.2 Standalone Router Deployment (`llm-d-router-epp`)
- Installed via the upstream Helm chart `oci://ghcr.io/llm-d/charts/llm-d-router-standalone:v1.0.0` (release name `llm-d-router`).
- Runs a single Pod containing **two tightly coupled containers** sharing a network namespace (`localhost`):
  1. **`envoy-proxy`** (`docker.io/envoyproxy/envoy:distroless-v1.33.2`): Listens on container port `8081` for incoming OpenAI HTTP requests.
  2. **`epp`** (`ghcr.io/llm-d/llm-d-router-endpoint-picker:v1.0.0`): Listens on gRPC port `9002` for Envoy `ext_proc` callbacks and port `9090` for authenticated Prometheus `/metrics`.

### 4.3 The Three Kubernetes Services in `llm-d-cpu-lab`
1. **`service/llm-d-router-epp` (`ClusterIP`, ports `80 -> 8081`, `9002`, `9090`)**:
   - The primary entrypoint for inference traffic. Port `80` forwards to Envoy's listener on port `8081`.
2. **`service/llm-d-router-epp-model-servers` (`ClusterIP: None`, port `8000`)**:
   - Headless service created by the `llm-d-router-standalone` Helm chart matching `llm-d.ai/guide: optimized-baseline`. Used so Envoy's dynamic forward proxy / original-dst cluster and DNS discovery can resolve individual model-server Pod IPs directly.
3. **`service/experimental-small-vllm-vllm-basic-service` (`ClusterIP`, port `8000`)**:
   - Standard Kubernetes `ClusterIP` Service selecting `llm-d.ai/role: decode`. Created specifically for baseline comparison experiments (`T02`, `T11`) to contrast standard Kubernetes service routing against `llm-d` inference-aware routing.

---

## 5. Request Data Plane vs. Monitoring Control Plane

```mermaid
sequenceDiagram
  autonumber
  participant Client as Client / Benchmark Runner
  participant Svc as Service: llm-d-router-epp (:80)
  participant Envoy as Envoy Sidecar (:8081)
  participant EPP as Endpoint Picker (:9002 / :9090)
  participant VLLM as vLLM CPU Pod (:8000 / :5556)
  participant GMP as GKE Managed Prometheus

  Client->>Svc: HTTP POST /v1/chat/completions
  Svc->>Envoy: Forward to container port :8081
  Envoy->>EPP: gRPC ext_proc (RequestHeaders + JSON Body)
  opt Precise Prefix-Cache Mode (T04 / T11)
    EPP->>VLLM: HTTP POST /v1/completions/render (Tokenize prompt)
    VLLM-->>EPP: Exact token_ids array
  end
  Note over EPP: Score candidate pods:<br/>1. Flow Control & Priority Band<br/>2. Prefix Cache Affinity (Approx or ZMQ kvBlockIndex)<br/>3. In-Flight Token Load (peakPrefillThroughput=350)
  EPP-->>Envoy: ext_proc HeaderMutation (Target Pod IP:8000)
  Envoy->>VLLM: HTTP POST /v1/chat/completions (Direct Pod IP:8000)
  VLLM-->>Envoy: HTTP 200 OK (SSE Token Stream)
  opt ZMQ KV Events Enabled
    VLLM--)EPP: ZMQ PUB (:5556) BlockStored / BlockRemoved
  end
  Envoy->>EPP: gRPC ext_proc (ResponseHeaders + Stream Completion)
  EPP-->>Envoy: Inject x-went-into-resp-headers: true
  Envoy-->>Client: HTTP 200 OK (SSE Token Stream)
  GMP->>EPP: Scrape :9090/metrics (every 10s)
  GMP->>VLLM: Scrape :8000/metrics (every 15s)
```

---

**Previous Chapter**: [**Chapter 01 — `llm-d` Fundamentals & Distributed Inference Concepts**](./01-llm-d-fundamentals.md)  
**Next Chapter**: [**Chapter 03 — End-to-End Request Lifecycle**](./03-request-lifecycle.md)
