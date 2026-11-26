output "api_load_balancer_ip" {
  description = "Kubernetes API endpoint for kubectl and Jenkins: https://<ip>:6443"
  value       = digitalocean_loadbalancer.api.ip
}

output "ingress_load_balancer_ip" {
  description = "Point the DNS A records of every public hostname (Odoo, Keycloak, Grafana, MinIO console) here"
  value       = digitalocean_loadbalancer.ingress.ip
}

output "control_planes" {
  value = { for d in digitalocean_droplet.control_plane : d.name => { public = d.ipv4_address, private = d.ipv4_address_private } }
}

output "workers" {
  value = { for d in digitalocean_droplet.worker : d.name => { public = d.ipv4_address, private = d.ipv4_address_private } }
}

output "registry_endpoint" {
  description = "Use as REGISTRY in Jenkins"
  value       = var.create_registry ? digitalocean_container_registry.this[0].endpoint : "registry.digitalocean.com/${var.registry_name}"
}
