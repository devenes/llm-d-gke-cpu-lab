# `T09` — Infrastructure Consistency, Live GCP Ownership & CPU-Only Safety Verification

## 1. Purpose and Learning Objectives
`T09` is the end-to-end infrastructure integrity and cloud-ownership audit. Its learning objectives are to:
1. Verify that all Terraform source files in [`infra/terraform/`](../../infra/terraform/main.tf) pass formatting (`terraform fmt -check`), schema validation (`terraform validate`), and a live state refresh (`terraform plan -detailed-exitcode` == `0`) across all `24` managed resources.
2. Cross-check Terraform state against **live Google Cloud APIs (`gcloud`)** to confirm that **zero unmanaged load balancers, forwarding rules, VPCs, or routers** were leaked outside Terraform state.
3. Verify that **zero live Kubernetes Pods** request GPU/TPU resources and **zero Kubernetes Services** expose external `LoadBalancer` or `NodePort` endpoints.

## 2. Hypothesis / Question Investigated
- **Question**: After deploying the full `llm-d` application stack and running tests `T00`–`T08`, does Terraform remain the 100% source of truth for all Google Cloud infrastructure (`0` drift, `0` leaked cloud resources), and does the live cluster remain strictly CPU-only and internal-only?

## 3. Relevant Infrastructure and Components
- **Terraform Root & State**: [`infra/terraform/`](../../infra/terraform/main.tf) (`24` managed resources in `terraform.tfstate`)
- **Live GCP APIs Queried**:
  - `gcloud compute forwarding-rules list --project=<project_id>`
  - `gcloud container clusters list --project=<project_id>`
  - `gcloud compute networks list --project=<project_id>`
  - `gcloud compute routers list --project=<project_id>`
  - `gcloud compute instances list --project=<project_id>`
- **Live Kubernetes APIs Queried**:
  - `kubectl get pods -n llm-d-cpu-lab -o json`
  - `kubectl get svc -n llm-d-cpu-lab -o json`
- **Runner Function**: `run_t09()` in [`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py#L1528-L1614)

## 4. Test Setup and Important Configuration
- `T09` is a strictly **read-only** audit (`-lock=false` on `terraform plan`).
- Keeping [`deploy/gateway/optional/gateway.yaml`](../../deploy/gateway/optional/gateway.yaml) disabled by default ensures that GKE's Gateway controller does not provision unmanaged Google Cloud Internal Load Balancers (`forwarding-rules`) outside Terraform state.

## 5. Step-by-Step Explanation of What the Test Runner Does
In `run_t09()` ([`scripts/benchmark_runner.py`](../../scripts/benchmark_runner.py)):
1. **Terraform Checks**:
   - Runs `terraform -chdir=infra/terraform fmt -check`.
   - Runs `terraform -chdir=infra/terraform validate -json`.
   - Runs `terraform -chdir=infra/terraform plan -detailed-exitcode -lock=false` and verifies `returncode == 0`.
   - Runs `terraform -chdir=infra/terraform state list` and counts the managed resources (`24`).
2. **Live GCP Inventory Cross-Check**:
   - Queries live forwarding rules, GKE clusters, VPC networks (`llm-d*`), Cloud Routers, and GCE instances (`gke-llm-d*`) in the target GCP project.
   - Verifies `forwarding_rules_count == 0`, `clusters == ["llm-d-cpu-lab"]`, `llm_d_vpcs == ["llm-d-cpu-lab-vpc"]`, `routers == ["llm-d-cpu-lab-router"]`, and `gke_instances == 2` (`c3-standard-22` + `e2-standard-4`).
3. **Live Kubernetes Pod & Service Safety Check**:
   - Inspects every container in every Pod in `llm-d-cpu-lab` to confirm `0` GPU/TPU resource requests or limits (`live_pod_accelerator_violations == 0`).
   - Inspects all Services in `llm-d-cpu-lab` (`llm-d-router-epp`, `llm-d-router-epp-model-servers`, `experimental-small-vllm-vllm-basic-service`) to confirm all have `spec.type == "ClusterIP"`.

## 6. Observed Results (From Stored Evidence Artifacts)
From [`artifacts/test-results/gap-closure-2026-10-23/T09-consistency-safety.json`](../../artifacts/test-results/gap-closure-2026-10-23/T09-consistency-safety.json) and [`artifacts/test-results/audit-2026-10-22/T09-consistency-safety.json`](../../artifacts/test-results/audit-2026-10-22/T09-consistency-safety.json):

| Audit Check | Observed Value | Passed |
|---|---|---|
| **Overall `status` / `execution_status` / `capability_status`** | **`PASS` / `PASS` / `PASS`** | `true` |
| **`terraform_fmt_clean` & `terraform_validate_clean`** | **`true` & `true`** | `true` |
| **`terraform_plan_exit_code` (`zero_drift`)** | **`0` (`true`)** | `true` |
| **`terraform_state_resource_count`** | **`24` resources** | `true` |
| **`live_gcp_inventory.forwarding_rules_count`** | **`0` (`[]`)** | `true` |
| **`live_gcp_inventory.clusters`** | **`["llm-d-cpu-lab"]`** | `true` |
| **`live_gcp_inventory.llm_d_vpcs`** | **`["llm-d-cpu-lab-vpc"]`** | `true` |
| **`live_gcp_inventory.routers`** | **`["llm-d-cpu-lab-router"]`** | `true` |
| **`live_gcp_inventory.gke_instances`** | `gke-llm-d-cpu-lab-cpu-inference-pool-b8d9470b-ghm4` (`c3-standard-22`, `RUNNING`), `gke-llm-d-cpu-lab-system-pool-474f1281-ghxf` (`e2-standard-4`, `RUNNING`) | `true` |
| **`live_pod_accelerator_violations`** | **`0`** | `true` |
| **`kubernetes_services`** | `3` Services, all `type: "ClusterIP"` | `true` |

## 7. Metric Definitions & How to Interpret Results
- **What a Zero-Drift Plan (`terraform plan -detailed-exitcode` == `0`) Means**:
  - In Terraform, `-detailed-exitcode` returns `0` when the live cloud state matches `.tf` configuration with zero changes needed, `1` on an error, and `2` when drift exists (changes are pending). An exit code of `0` proves that no out-of-band modifications were made to any Terraform-managed GCP resource.
- **Why Checking `forwarding_rules_count == 0` Also Matters**:
  - `terraform plan` only checks resources tracked in `terraform.tfstate`. If a Kubernetes `Service` of `type: LoadBalancer` or a GKE `Gateway` had been created in Kubernetes, GKE would have provisioned GCP forwarding rules outside Terraform state. Querying `gcloud compute forwarding-rules list` directly proves zero unmanaged load balancers exist.

## 8. What the Evidence Proves
- All `24` Google Cloud resources for `llm-d-gke-cpu-lab` are tracked cleanly in Terraform state with zero configuration drift, zero unmanaged load balancers, zero external Kubernetes Services, and zero GPU/TPU references.

## 9. What the Evidence Does Not Prove
- `T09` audits infrastructure state and resource inventory; functional inference routing and telemetry ingestion are verified in `T01`–`T07` and `T10`–`T14`.

## 10. Known Limitations, Caveats, and Sources of Measurement Bias
- Kubernetes resources inside the cluster (Deployments, Services, CRDs) are deployed via Helm and Kustomize (`scripts/deploy-llm-d.sh`) rather than the Terraform Kubernetes provider, which is standard practice so cluster infrastructure lifecycle (`infra/terraform/`) and application lifecycle (`deploy/`) remain cleanly decoupled. When the GKE cluster is destroyed via Terraform in Phase B, all in-cluster Kubernetes objects are automatically removed with the cluster control plane.

## 11. Exact Historical Evidence Paths
- Gap-Closure Audit Run: [`artifacts/test-results/gap-closure-2026-10-23/T09-consistency-safety.json`](../../artifacts/test-results/gap-closure-2026-10-23/T09-consistency-safety.json)
- Primary Audited Run: [`artifacts/test-results/audit-2026-10-22/T09-consistency-safety.json`](../../artifacts/test-results/audit-2026-10-22/T09-consistency-safety.json)
- Initial Baseline Run: [`artifacts/test-results/baseline-2026-10-22/T09-consistency-safety.json`](../../artifacts/test-results/baseline-2026-10-22/T09-consistency-safety.json)

## 12. How a Future Operator Could Repeat the Test
*(Documentation only — do not execute during teardown phase)*:
```bash
python3 scripts/benchmark_runner.py --tests T09 --output-dir artifacts/test-results/manual-recheck
```

## 13. Dependencies, Safety Considerations, and Cluster Impact
- **Dependencies**: Requires `terraform`, `gcloud`, and `kubectl` access.
- **Safety & Cluster Impact**: **100% read-only**.

## 14. Concise Conclusion
`T09` passed across all runs, confirming zero Terraform drift across all 24 managed resources, zero unmanaged GCP forwarding rules/load balancers, internal-only `ClusterIP` Services, and zero accelerator violations.

---

**Previous Test**: [**`T08 — P/D Disaggregation Feasibility`**](./T08-pd-disaggregation-feasibility.md) | **Back to Test Catalog**: [**`docs/tests/README.md`**](./README.md) | **Next Test**: [**`T10 — Monitoring & Telemetry Correctness`**](./T10-monitoring-and-telemetry.md)
