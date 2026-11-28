locals {
  required_apis = [
    "compute.googleapis.com",
    "container.googleapis.com",
    "iam.googleapis.com",
    "logging.googleapis.com",
    "monitoring.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "cloudquotas.googleapis.com",
    "networkservices.googleapis.com",
  ]

  node_sa_roles = [
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/monitoring.viewer",
    "roles/stackdriver.resourceMetadata.writer",
    "roles/artifactregistry.reader",
    "roles/container.defaultNodeServiceAccount",
  ]

  pods_range_name     = "pods"
  services_range_name = "services"

  profiles = {
    "official-cpu" = {
      system_machine_type    = "e2-standard-4"
      system_node_count      = 1
      system_min_nodes       = 1
      system_max_nodes       = 2
      system_disk_size_gb    = 50
      system_disk_type       = "pd-balanced"
      inference_machine_type = "c3-highcpu-88"
      inference_node_count   = 2
      inference_min_nodes    = 2
      inference_max_nodes    = 3
      inference_disk_size_gb = 100
      inference_disk_type    = "pd-balanced"
    }
    "experimental-small" = {
      system_machine_type    = "e2-standard-4"
      system_node_count      = 1
      system_min_nodes       = 1
      system_max_nodes       = 1
      system_disk_size_gb    = 50
      system_disk_type       = "pd-balanced"
      inference_machine_type = "c3-standard-22"
      inference_node_count   = 1
      inference_min_nodes    = 1
      inference_max_nodes    = 1
      inference_disk_size_gb = 100
      inference_disk_type    = "pd-balanced"
    }
  }

  selected_profile       = local.profiles[var.deployment_profile]
  system_machine_type    = var.system_machine_type_override != "" ? var.system_machine_type_override : local.selected_profile.system_machine_type
  inference_machine_type = var.inference_machine_type_override != "" ? var.inference_machine_type_override : local.selected_profile.inference_machine_type

  common_labels = {
    project     = "llm-d-gke-cpu-lab"
    managed_by  = "terraform"
    profile     = var.deployment_profile
    accelerator = "cpu-only"
  }
}
