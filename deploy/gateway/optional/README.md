# Optional GKE Gateway Mode

By default, this lab deploys `llm-d` in **Standalone Router Mode** (`oci://ghcr.io/llm-d/charts/llm-d-router-standalone`), where an Envoy proxy runs as a sidecar inside the `llm-d-router-epp` Pod.

## Infrastructure Ownership Note

When a Kubernetes `Gateway` resource using the `gke-l7-regional-external-managed` or `gke-l7-rilb` `GatewayClass` is applied on GKE, the GKE Gateway controller dynamically provisions Google Cloud Load Balancing resources outside of Terraform state.

To preserve strict Terraform ownership of all direct Google Cloud infrastructure:

1. Standalone Router mode is the default and primary mode for all tests (`T00`–`T09`).
2. The optional proxy-only subnet in Terraform (`enable_optional_gateway_subnet`) is set to `false` by default.
3. The `gateway.yaml` manifest in this directory is provided for reference only and is **not** applied during standard lab execution.
