output "project_id" {
  description = "GCP Project ID."
  value       = var.project_id
}

output "region" {
  description = "GCP Region."
  value       = var.region
}

output "zone" {
  description = "GCP Zone."
  value       = var.zone
}

output "cluster_name" {
  description = "GKE Standard cluster name."
  value       = google_container_cluster.primary.name
}

output "cluster_endpoint" {
  description = "GKE control plane endpoint."
  value       = google_container_cluster.primary.endpoint
  sensitive   = true
}

output "namespace" {
  description = "Default Kubernetes namespace for llm-d workloads."
  value       = var.namespace
}

output "deployment_profile" {
  description = "Active CPU deployment topology profile."
  value       = var.deployment_profile
}

output "system_node_pool" {
  description = "System node pool summary."
  value = {
    name         = google_container_node_pool.system_pool.name
    machine_type = local.system_machine_type
    node_count   = local.selected_profile.system_node_count
  }
}

output "inference_node_pool" {
  description = "CPU inference node pool summary."
  value = {
    name         = google_container_node_pool.cpu_inference_pool.name
    machine_type = local.inference_machine_type
    node_count   = local.selected_profile.inference_node_count
  }
}

output "node_service_account_email" {
  description = "Least-privilege service account email attached to GKE nodes."
  value       = google_service_account.gke_nodes.email
}

output "kubectl_connection_command" {
  description = "Command to configure local kubeconfig for the GKE cluster."
  value       = "gcloud container clusters get-credentials ${google_container_cluster.primary.name} --zone ${var.zone} --project ${var.project_id}"
}

output "monitoring_dashboard_id" {
  description = "Cloud Monitoring dashboard resource name."
  value       = google_monitoring_dashboard.llm_d_cpu_dashboard.id
}
