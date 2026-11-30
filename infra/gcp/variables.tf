variable "project_id" {
  type = string
}

variable "region" {
  type    = string
  default = "northamerica-northeast2"
}

variable "zone" {
  type    = string
  default = "northamerica-northeast2-a"
}

variable "cluster_name" {
  type    = string
  default = "bank-gke"
}

variable "machine_type" {
  type    = string
  default = "e2-standard-4"
}

variable "node_count" {
  type    = number
  default = 2
}
