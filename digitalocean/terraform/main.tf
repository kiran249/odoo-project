locals {
  tag_cluster = var.name
  tag_cp      = "${var.name}-control-plane"
  tag_worker  = "${var.name}-worker"
}

resource "digitalocean_vpc" "this" {
  name     = "${var.name}-vpc"
  region   = var.region
  ip_range = var.vpc_cidr
}

resource "digitalocean_tag" "cluster" {
  name = local.tag_cluster
}

resource "digitalocean_tag" "control_plane" {
  name = local.tag_cp
}

resource "digitalocean_tag" "worker" {
  name = local.tag_worker
}

# --- Droplets ---------------------------------------------------------------

resource "digitalocean_droplet" "control_plane" {
  count      = var.control_plane_count
  name       = "${var.name}-cp-${count.index + 1}"
  region     = var.region
  size       = var.control_plane_size
  image      = var.image
  vpc_uuid   = digitalocean_vpc.this.id
  ssh_keys   = var.ssh_key_fingerprints
  monitoring = true
  tags       = [digitalocean_tag.cluster.id, digitalocean_tag.control_plane.id]

  lifecycle {
    ignore_changes = [image, ssh_keys]
  }
}

resource "digitalocean_droplet" "worker" {
  count      = var.worker_count
  name       = "${var.name}-worker-${count.index + 1}"
  region     = var.region
  size       = var.worker_size
  image      = var.image
  vpc_uuid   = digitalocean_vpc.this.id
  ssh_keys   = var.ssh_key_fingerprints
  monitoring = true
  tags       = [digitalocean_tag.cluster.id, digitalocean_tag.worker.id]

  lifecycle {
    ignore_changes = [image, ssh_keys]
  }
}

# --- Load balancers ---------------------------------------------------------

# Kubernetes API for clients outside the cluster (kubectl, Jenkins). Nodes
# themselves do not use it: see ansible/ (k8s-api.internal).
resource "digitalocean_loadbalancer" "api" {
  name      = "${var.name}-api"
  region    = var.region
  vpc_uuid  = digitalocean_vpc.this.id
  size_unit = 1

  droplet_tag = digitalocean_tag.control_plane.id

  forwarding_rule {
    entry_protocol  = "tcp"
    entry_port      = 6443
    target_protocol = "tcp"
    target_port     = 6443
  }

  healthcheck {
    protocol                 = "tcp"
    port                     = 6443
    check_interval_seconds   = 5
    response_timeout_seconds = 3
    healthy_threshold        = 2
    unhealthy_threshold      = 3
  }

  firewall {
    allow = [for c in var.api_allowed_cidrs : "cidr:${c}"]
  }

  depends_on = [digitalocean_droplet.control_plane]
}

# Public HTTP/HTTPS entry point. TLS is terminated by Traefik in the cluster
# (cert-manager certificates), so the load balancer passes TCP through and
# adds a PROXY protocol header carrying the client address.
resource "digitalocean_loadbalancer" "ingress" {
  name      = "${var.name}-ingress"
  region    = var.region
  vpc_uuid  = digitalocean_vpc.this.id
  size_unit = 1

  droplet_tag           = digitalocean_tag.worker.id
  enable_proxy_protocol = true

  forwarding_rule {
    entry_protocol  = "tcp"
    entry_port      = 80
    target_protocol = "tcp"
    target_port     = 30080
  }

  forwarding_rule {
    entry_protocol  = "tcp"
    entry_port      = 443
    target_protocol = "tcp"
    target_port     = 30443
  }

  healthcheck {
    protocol                 = "tcp"
    port                     = 30080
    check_interval_seconds   = 10
    response_timeout_seconds = 5
    healthy_threshold        = 3
    unhealthy_threshold      = 3
  }

  depends_on = [digitalocean_droplet.worker]
}

# --- Firewall ---------------------------------------------------------------

resource "digitalocean_firewall" "cluster" {
  name = "${var.name}-fw"
  tags = [digitalocean_tag.cluster.id]

  # Everything between nodes, over the VPC (API server, etcd, kubelet,
  # Calico VXLAN on UDP 4789, NodePorts, ...)
  inbound_rule {
    protocol         = "tcp"
    port_range       = "1-65535"
    source_addresses = [var.vpc_cidr]
  }
  inbound_rule {
    protocol         = "udp"
    port_range       = "1-65535"
    source_addresses = [var.vpc_cidr]
  }
  inbound_rule {
    protocol         = "icmp"
    source_addresses = [var.vpc_cidr]
  }

  inbound_rule {
    protocol         = "tcp"
    port_range       = "22"
    source_addresses = var.admin_cidrs
  }

  inbound_rule {
    protocol                  = "tcp"
    port_range                = "6443"
    source_load_balancer_uids = [digitalocean_loadbalancer.api.id]
  }

  inbound_rule {
    protocol                  = "tcp"
    port_range                = "30080"
    source_load_balancer_uids = [digitalocean_loadbalancer.ingress.id]
  }
  inbound_rule {
    protocol                  = "tcp"
    port_range                = "30443"
    source_load_balancer_uids = [digitalocean_loadbalancer.ingress.id]
  }

  outbound_rule {
    protocol              = "tcp"
    port_range            = "1-65535"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }
  outbound_rule {
    protocol              = "udp"
    port_range            = "1-65535"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }
  outbound_rule {
    protocol              = "icmp"
    destination_addresses = ["0.0.0.0/0", "::/0"]
  }
}

# --- Private container registry ----------------------------------------------

resource "digitalocean_container_registry" "this" {
  count                  = var.create_registry ? 1 : 0
  name                   = var.registry_name
  subscription_tier_slug = var.registry_tier
  region                 = var.region
}

# --- Project (groups the resources in the DigitalOcean console) -------------

resource "digitalocean_project" "this" {
  name        = var.name
  description = "Self-managed Kubernetes for the Odoo platform"
  purpose     = "Web Application"
  environment = "Production"
  resources = concat(
    digitalocean_droplet.control_plane[*].urn,
    digitalocean_droplet.worker[*].urn,
    [digitalocean_loadbalancer.api.urn, digitalocean_loadbalancer.ingress.urn],
  )
}

# --- Ansible inventory ------------------------------------------------------

resource "local_file" "inventory" {
  filename        = "${path.module}/../ansible/inventory.ini"
  file_permission = "0644"
  content = templatefile("${path.module}/templates/inventory.ini.tftpl", {
    control_planes = digitalocean_droplet.control_plane
    workers        = digitalocean_droplet.worker
    api_lb_ip      = digitalocean_loadbalancer.api.ip
    ssh_user       = var.ssh_user
    vpc_cidr       = var.vpc_cidr
  })
}
