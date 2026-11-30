variable "subscription_id" {
  type = string
}

variable "location" {
  type    = string
  default = "canadacentral"
}

variable "cluster_name" {
  type    = string
  default = "bank-aks"
}

# null = AKS default version. Check: az aks get-versions --location canadacentral
variable "kubernetes_version" {
  type    = string
  default = null
}

variable "vm_size" {
  type    = string
  default = "Standard_D2as_v4"
}

variable "node_count" {
  type    = number
  default = 2
}
