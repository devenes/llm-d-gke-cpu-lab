# Terraform Infrastructure — llm-d CPU-Only GKE Lab

This directory contains the Terraform root module that provisions all direct Google Cloud Platform infrastructure for the `llm-d` CPU-only inference lab.

## Owned Resources

- **Project APIs** (`apis.tf`): `compute`, `container`, `iam`, `logging`, `monitoring`, `cloudresourcemanager`, `cloudquotas`, `networkservices`.
- **Networking** (`network.tf`):
  - Dedicated VPC (`llm-d-cpu-lab-vpc`)
  - Node subnet (`10.10.0.0/24`) with secondary ranges for Pods (`10.20.0.0/16`) and Services (`10.30.0.0/20`)
  - Cloud Router and Cloud NAT for outbound model weight and container image pulls
  - Internal VPC firewall rules for HTTP (`80`, `8000`, `8080`, `8081`, `8200`), gRPC `ext_proc` (`9002`, `9003`), Prometheus metrics (`9090`), and ZMQ KV-cache event sockets (`5556`, `5559`, `5600`)
- **Identity & Access Management** (`iam.tf`):
  - Dedicated least-privilege GKE node service account (`llm-d-cpu-lab-node-sa`) without service-account keys
- **GKE Standard Cluster** (`gke.tf` & `node-pools.tf`):
  - Zonal GKE Standard cluster (`us-west4-a`) on the `REGULAR` release channel
  - Workload Identity Federation (`<project_id>.svc.id.goog`)
  - Google Cloud Managed Service for Prometheus (`managed_prometheus`) with automatic application monitoring (`scope = "ALL"`)
  - Strictly **CPU-only** node pools (`system-pool` and `cpu-inference-pool`), supporting two profiles:
    - `official-cpu`: `1x e2-standard-4` system node + `2x c3-highcpu-88` inference nodes (180 vCPUs initial, up to 272 vCPUs with scale-out)
    - `experimental-small`: `1x e2-standard-4` system node + `1x c3-standard-22` inference node (26 vCPUs total)
- **Observability** (`monitoring.tf`):
  - Cloud Monitoring Dashboard (`llm-d CPU Inference Lab (llm-d-cpu-lab)`) covering container CPU/memory, restarts, vLLM TTFT/throughput/prefix-cache/queue metrics, and llm-d EPP routing/flow-control/KV-event metrics.

## Usage

```bash
cd infra/terraform
terraform fmt -check
terraform init
terraform validate
terraform plan -var="deployment_profile=experimental-small" -out=tfplan
terraform apply tfplan
```
