# The AI Gateway in Konnect, once per region
# Each region is a Terraform workspace, east or west, with its own state and control plane.
# State is kept in Git, so nothing secret may be managed here. See docs/architecture.md.
# There is no backend block on purpose: with one, a fresh checkout cannot start with a region selected.
terraform {
  required_version = ">= 1.7"

  required_providers {
    konnect = {
      source  = "kong/konnect"
      version = "~> 3.33"
    }
  }
}

# Reads the token from the KONNECT_TOKEN environment variable
provider "konnect" {
  server_url = "https://us.api.konghq.com"
}

locals {
  region = terraform.workspace
}

resource "konnect_ai_gateway" "main" {
  name            = "ai-gateway-${local.region}"
  display_name    = "AI Gateway ${title(local.region)}"
  description     = "Models and MCP servers, ${local.region}"
  deployment_type = "hybrid"

  proxy_urls = [{
    host     = "localhost"
    port     = 8000
    protocol = "http"
  }]

  lifecycle {
    precondition {
      condition     = contains(["east", "west"], local.region)
      error_message = "Choose a region first: export TF_WORKSPACE=east, or west."
    }
  }
}

# Lets the gateway connect to Konnect. This is the public part. The private key stays local.
resource "konnect_ai_gateway_data_plane_certificate" "main" {
  gateway_id = konnect_ai_gateway.main.id
  title      = "local-data-plane"
  cert       = file("${path.module}/../certs/data-plane.crt")
}
