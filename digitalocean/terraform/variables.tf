variable "name" {
  description = "Prefix for every resource (droplet names become <name>-cp-1, <name>-worker-1, ...)"
  type        = string
  default     = "odoo-k8s"
}

variable "region" {
  description = "DigitalOcean region slug"
  type        = string
  default     = "fra1"
}

variable "vpc_cidr" {
  description = "VPC range. Must not overlap the pod (192.168.0.0/16) or service (10.96.0.0/12) ranges."
  type        = string
  default     = "10.20.0.0/16"
}

variable "image" {
  description = "Droplet image"
  type        = string
  default     = "ubuntu-24-04-x64"
}

variable "control_plane_count" {
  description = <<-EOT
    Number of control-plane droplets. etcd needs a majority to work: with 2
    members, losing either one stops the API server (running pods keep
    running). 3 is the smallest count that survives losing one node.
  EOT
  type        = number
  default     = 2
}

variable "control_plane_size" {
  description = "Droplet size for control-plane nodes (etcd + API server)"
  type        = string
  default     = "s-2vcpu-4gb"
}

variable "worker_count" {
  description = "Number of worker droplets"
  type        = number
  default     = 4
}

variable "worker_size" {
  description = "Droplet size for worker nodes. 4 x s-4vcpu-8gb fits the platform for ~10 concurrent users with room to lose one node."
  type        = string
  default     = "s-4vcpu-8gb"
}

variable "ssh_key_fingerprints" {
  description = "Fingerprints of SSH keys already added to your DigitalOcean account"
  type        = list(string)
}

variable "admin_cidrs" {
  description = "Addresses allowed to SSH to the droplets (your office/VPN, the machine that runs Ansible)"
  type        = list(string)
}

variable "api_allowed_cidrs" {
  description = "Addresses allowed to reach the Kubernetes API through its load balancer (admins and the Jenkins agent)"
  type        = list(string)
}

variable "create_registry" {
  description = "Create the DigitalOcean Container Registry. Set false if the account already has one (one registry per account)."
  type        = bool
  default     = true
}

variable "registry_name" {
  description = "Container registry name (globally unique). Images go to registry.digitalocean.com/<registry_name>/..."
  type        = string
  default     = "odoo-platform"
}

variable "registry_tier" {
  description = "Registry plan: starter (1 repository), basic (5), professional. The platform pushes 2 repositories (odoo, minio)."
  type        = string
  default     = "basic"
}

variable "ssh_user" {
  description = "SSH user Ansible connects as"
  type        = string
  default     = "root"
}
