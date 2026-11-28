resource "google_compute_network" "vpc" {
  project                 = var.project_id
  name                    = "${var.cluster_name}-vpc"
  auto_create_subnetworks = false
  description             = "Dedicated VPC network for CPU-only llm-d GKE lab"

  depends_on = [google_project_service.apis]
}

resource "google_compute_subnetwork" "nodes" {
  project                  = var.project_id
  name                     = "${var.cluster_name}-nodes"
  ip_cidr_range            = var.node_subnet_cidr
  region                   = var.region
  network                  = google_compute_network.vpc.id
  private_ip_google_access = true
  description              = "Primary node subnet with Pod and Service secondary ranges"

  secondary_ip_range {
    range_name    = local.pods_range_name
    ip_cidr_range = var.pods_subnet_cidr
  }

  secondary_ip_range {
    range_name    = local.services_range_name
    ip_cidr_range = var.services_subnet_cidr
  }
}

resource "google_compute_subnetwork" "proxy_only" {
  count         = var.enable_optional_gateway_subnet ? 1 : 0
  project       = var.project_id
  name          = "${var.cluster_name}-proxy-only"
  ip_cidr_range = var.proxy_subnet_cidr
  region        = var.region
  network       = google_compute_network.vpc.id
  purpose       = "REGIONAL_MANAGED_PROXY"
  role          = "ACTIVE"
}

resource "google_compute_router" "router" {
  project = var.project_id
  name    = "${var.cluster_name}-router"
  region  = var.region
  network = google_compute_network.vpc.id
}

resource "google_compute_router_nat" "nat" {
  project                            = var.project_id
  name                               = "${var.cluster_name}-nat"
  router                             = google_compute_router.router.name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "ALL_SUBNETWORKS_ALL_IP_RANGES"

  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

resource "google_compute_firewall" "allow_internal" {
  project     = var.project_id
  name        = "${var.cluster_name}-allow-internal"
  network     = google_compute_network.vpc.name
  description = "Allow internal pod-to-pod and node-to-pod communication (HTTP, gRPC ext_proc, ZMQ KV events)"

  direction = "INGRESS"
  priority  = 1000

  source_ranges = [
    var.node_subnet_cidr,
    var.pods_subnet_cidr,
    var.services_subnet_cidr,
  ]

  allow {
    protocol = "tcp"
    ports    = ["80", "5556", "5559", "5600", "8000", "8080", "8081", "8200", "9002", "9003", "9090"]
  }

  allow {
    protocol = "icmp"
  }
}
