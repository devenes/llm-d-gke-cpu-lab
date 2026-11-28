variable "project_id" {
  description = "Google Cloud Project ID where the CPU-only llm-d lab is provisioned."
  type        = string
  default     = "your-gcp-project-id"

  validation {
    condition     = length(trimspace(var.project_id)) > 0
    error_message = "project_id must not be empty."
  }
}

variable "region" {
  description = "GCP region for VPC subnetworks, Cloud Router, and Cloud NAT."
  type        = string
  default     = "us-west4"
}

variable "zone" {
  description = "GCP zone for the zonal GKE Standard cluster and CPU node pools."
  type        = string
  default     = "us-west4-a"
}

variable "cluster_name" {
  description = "Name of the GKE Standard cluster."
  type        = string
  default     = "llm-d-cpu-lab"
}

variable "namespace" {
  description = "Default Kubernetes namespace for llm-d CPU inference workloads."
  type        = string
  default     = "llm-d-cpu-lab"
}

variable "deployment_profile" {
  description = "CPU deployment topology profile: 'official-cpu' (2-3x c3-highcpu-88) or 'experimental-small' (1x c3-standard-22 + 1x e2-standard-4)."
  type        = string
  default     = "experimental-small"

  validation {
    condition     = contains(["official-cpu", "experimental-small"], var.deployment_profile)
    error_message = "deployment_profile must be either 'official-cpu' or 'experimental-small'."
  }
}

variable "system_machine_type_override" {
  description = "Optional override for system node pool GCE machine type (CPU-only)."
  type        = string
  default     = ""

  validation {
    condition     = var.system_machine_type_override == "" || !can(regex("^(a2|a3|a4|g2|ct|tpu)", var.system_machine_type_override))
    error_message = "GPU and TPU machine families are strictly prohibited in this CPU-only lab."
  }
}

variable "inference_machine_type_override" {
  description = "Optional override for inference node pool GCE machine type (CPU-only)."
  type        = string
  default     = ""

  validation {
    condition     = var.inference_machine_type_override == "" || !can(regex("^(a2|a3|a4|g2|ct|tpu)", var.inference_machine_type_override))
    error_message = "GPU and TPU machine families are strictly prohibited in this CPU-only lab."
  }
}

variable "node_subnet_cidr" {
  description = "Primary IPv4 CIDR range for the GKE node subnet."
  type        = string
  default     = "10.10.0.0/24"
}

variable "pods_subnet_cidr" {
  description = "Secondary IPv4 CIDR range for GKE pods."
  type        = string
  default     = "10.20.0.0/16"
}

variable "services_subnet_cidr" {
  description = "Secondary IPv4 CIDR range for GKE services."
  type        = string
  default     = "10.30.0.0/20"
}

variable "enable_optional_gateway_subnet" {
  description = "Whether to provision a regional managed proxy-only subnet for optional GKE Gateway API experiments. Disabled by default to preserve strict Terraform ownership."
  type        = bool
  default     = false
}

variable "proxy_subnet_cidr" {
  description = "CIDR range for the optional regional Envoy proxy-only subnet."
  type        = string
  default     = "10.10.1.0/24"
}
