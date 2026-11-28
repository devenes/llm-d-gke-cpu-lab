# Kubernetes Monitoring Configuration (GKE Managed Service for Prometheus)

This directory contains the Kubernetes-level monitoring configuration for scraping Prometheus metrics into Google Cloud Managed Service for Prometheus (GMP):

1. **vLLM CPU Model Servers (`podmonitoring-vllm.yaml`)**:
   - Scrapes `/metrics` on port `8000` (`modelserver`) every `15s` for all Pods matching `llm-d.ai/role: decode`.
   - GKE Automatic Application Monitoring (`scope = "ALL"`) is also enabled on the cluster via Terraform (`infra/terraform/gke.tf`).

2. **llm-d Router / Endpoint Picker (`../llm-d/monitoring-gke.values.yaml`)**:
   - Layered into the `llm-d-router-standalone` Helm chart release (`router.monitoring.provider.name=gmp`), which creates an authenticated `PodMonitoring` resource scraping `:9090/metrics` on the EPP Pod every `10s`.

3. **Cloud Monitoring Dashboard (`../../infra/terraform/monitoring.tf`)**:
   - Provisioned via Terraform (`google_monitoring_dashboard.llm_d_cpu_dashboard`) with panels for Pod CPU/memory, restarts, vLLM TTFT/throughput/prefix-cache/queue depth, and llm-d EPP routing/flow-control/KV-event metrics.
