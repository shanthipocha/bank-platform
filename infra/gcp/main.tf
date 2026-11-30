resource "google_container_cluster" "gke" {
  name     = var.cluster_name
  location = var.zone # zonal cluster: one zone, so only var.node_count nodes

  # Node pool is managed separately; GKE needs 1 temporary node to create the cluster
  remove_default_node_pool = true
  initial_node_count       = 1

  deletion_protection = false # lets terraform destroy work
  networking_mode     = "VPC_NATIVE"
  ip_allocation_policy {}

  # Cloud Logging and Cloud Monitoring (the CloudWatch / Azure Monitor equivalent).
  # Part of the cluster, so destroy removes the integration too.
  logging_config {
    enable_components = ["SYSTEM_COMPONENTS", "WORKLOADS"]
  }
  monitoring_config {
    enable_components = ["SYSTEM_COMPONENTS"]
    managed_prometheus {
      enabled = false # we run our own Prometheus
    }
  }

  resource_labels = { project = "bank-platform", managed = "terraform" }
}

resource "google_container_node_pool" "default" {
  name       = "default"
  cluster    = google_container_cluster.gke.id
  node_count = var.node_count

  node_config {
    machine_type = var.machine_type
    disk_size_gb = 50
    disk_type    = "pd-balanced"
    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]
    labels       = { project = "bank-platform", managed = "terraform" }
  }
}
