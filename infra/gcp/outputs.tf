output "cluster_name" {
  value = google_container_cluster.gke.name
}

output "location" {
  value = google_container_cluster.gke.location
}

output "configure_kubectl" {
  value = "gcloud container clusters get-credentials ${var.cluster_name} --zone ${var.zone} --project ${var.project_id}"
}
