terraform {
  # 1.7 for the mock providers in tests/.
  required_version = ">= 1.7"

  required_providers {
    routeros = {
      source  = "terraform-routeros/routeros"
      version = "~> 1.99"
    }
    onepassword = {
      source  = "1Password/onepassword"
      version = "~> 3.4"
    }
  }

  # The state holds every value in plain text, the passwords included: it lives in the cluster, as the
  # Secret default/tfstate-default-mikrotik-router (with a Lease as the lock), not in Git or on a PC.
  backend "kubernetes" {
    secret_suffix = "mikrotik-router"
    namespace     = "default"
    config_path   = "~/.kube/config"
  }
}

# Signs in from the environment: OP_ACCOUNT (the 1Password desktop app) or OP_SERVICE_ACCOUNT_TOKEN.
# README.md has both.
provider "onepassword" {}

# The REST API over HTTPS (www-ssl), which bootstrap.rsc switches on with a self-signed certificate;
# hence insecure. The router only answers from the LAN.
provider "routeros" {
  hosturl  = "https://192.168.1.1"
  username = module.secrets.router_username
  password = module.secrets.router_password
  insecure = true
}
