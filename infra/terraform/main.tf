# Entrypoint documentation file for the llm-d GKE CPU-Only Lab Terraform root module.
# Resources are organized across:
# - apis.tf        : Google Cloud API enablement
# - network.tf     : Dedicated VPC, Subnet, Secondary Ranges, Cloud Router, Cloud NAT, Firewall
# - iam.tf         : Least-privilege GKE Node Service Account and IAM bindings
# - gke.tf         : Zonal GKE Standard cluster with Workload Identity & Managed Prometheus
# - node-pools.tf  : CPU-only system and Intel Sapphire Rapids (C3) inference node pools
# - monitoring.tf  : Cloud Monitoring Dashboard for Kubernetes, vLLM, and llm-d EPP metrics
# - outputs.tf     : Cluster metadata, profile details, and kubectl connection command
