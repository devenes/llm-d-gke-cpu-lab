resource "google_container_node_pool" "system_pool" {
  provider   = google-beta
  project    = var.project_id
  name       = "system-pool"
  location   = var.zone
  cluster    = google_container_cluster.primary.id
  node_count = local.selected_profile.system_node_count

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  node_config {
    machine_type    = local.system_machine_type
    disk_size_gb    = local.selected_profile.system_disk_size_gb
    disk_type       = local.selected_profile.system_disk_type
    image_type      = "COS_CONTAINERD"
    service_account = google_service_account.gke_nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    labels = {
      role                        = "system"
      "llm-d.ai/node-role"        = "system"
      "llm-d.ai/deployment-tier"  = var.deployment_profile
      "llm-d.ai/accelerator-type" = "cpu-only"
    }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }
}

resource "google_container_node_pool" "cpu_inference_pool" {
  provider   = google-beta
  project    = var.project_id
  name       = "cpu-inference-pool"
  location   = var.zone
  cluster    = google_container_cluster.primary.id
  node_count = local.selected_profile.inference_node_count

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  node_config {
    machine_type    = local.inference_machine_type
    disk_size_gb    = local.selected_profile.inference_disk_size_gb
    disk_type       = local.selected_profile.inference_disk_type
    image_type      = "COS_CONTAINERD"
    service_account = google_service_account.gke_nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]

    labels = {
      role                        = "cpu-inference"
      "llm-d.ai/node-role"        = "inference"
      "llm-d.ai/deployment-tier"  = var.deployment_profile
      "llm-d.ai/accelerator-type" = "cpu-only"
      "llm-d.ai/cpu-family"       = "intel-sapphire-rapids"
    }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }
}
