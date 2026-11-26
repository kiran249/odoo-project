terraform {
  required_version = ">= 1.6"

  required_providers {
    digitalocean = {
      source  = "digitalocean/digitalocean"
      version = ">= 2.40, < 3.0"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
  }

  # Keep state somewhere shared once more than one person runs this, e.g. a
  # DigitalOcean Spaces bucket through the "s3" backend. See README.
}

# Reads DIGITALOCEAN_TOKEN from the environment.
provider "digitalocean" {}
