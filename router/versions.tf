# OpenTofu, as tofu-controller runs it in the cluster (configuration/router-terraform.yaml). The
# state backend isn't here: tofu-controller sets its own, a Kubernetes Secret
# (flux-system/tfstate-default-mikrotik-router). README.md has the emergency route from a PC.
terraform {
  # 1.8 for the mock providers in tests/.
  required_version = ">= 1.8"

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
}

# Signs in from the environment. In the cluster: OP_CONNECT_HOST and OP_CONNECT_TOKEN, the Connect
# server the 1Password operator already uses.
provider "onepassword" {}

# The REST API over HTTPS (www-ssl), which bootstrap.rsc switches on with a self-signed certificate;
# hence insecure. The router only answers from the LAN, the cluster's nodes included.
provider "routeros" {
  hosturl  = "https://192.168.1.1"
  username = module.secrets.router_username
  password = module.secrets.router_password
  insecure = true
}
