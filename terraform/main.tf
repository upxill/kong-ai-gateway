# The AI Gateway in Konnect, once per region
# Each region is a Terraform workspace, east or west, with its own state and control plane.
# State is kept in Git, so nothing secret may be managed here. See README.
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
  description     = "Practice AI Gateway in front of Gemini, ${local.region}"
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

# --- Provider: who runs the model ---

# Tells the gateways to read secrets from their own environment variables that start with AI_
resource "konnect_ai_gateway_vault" "environment" {
  gateway_id = konnect_ai_gateway.main.id

  env = {
    name        = "environment"
    description = "Environment variables of the gateway containers"
    config = {
      prefix = "AI_"
    }
  }
}

resource "konnect_ai_gateway_model_provider" "gemini" {
  gateway_id = konnect_ai_gateway.main.id

  gemini = {
    name         = "gemini"
    display_name = "Google Gemini"
    config = {
      auth = {
        basic = {
          headers = [{
            name = "x-goog-api-key"
            # A reference, not the key: each gateway reads its variable AI_GEMINI_API_KEY
            value = "{vault://${konnect_ai_gateway_vault.environment.env.name}/gemini-api-key}"
          }]
        }
      }
    }
  }
}

# --- Callers: who may use it ---

locals {
  # Shared with the API gateway project. These are identifiers, not secrets.
  entra_tenant_id = "d2b71c13-af02-4110-8fba-7459cec3dd52"
  entra_api_id    = "f23750c7-ecd1-4ab7-b9cd-18b340dd67eb" # the app that tokens are issued for

  # Entra apps that may call: name = application (client) ID
  callers = {
    kong-api = "f23750c7-ecd1-4ab7-b9cd-18b340dd67eb"
  }
}

# Callers send an access token from Entra ID: "Authorization: Bearer <token>"
resource "konnect_ai_gateway_auth_strategy" "entra" {
  gateway_id = konnect_ai_gateway.main.id

  openid_connect = {
    name         = "entra-id"
    display_name = "Microsoft Entra ID"
    config = {
      issuer            = "https://login.microsoftonline.com/${local.entra_tenant_id}/v2.0"
      auth_methods      = ["bearer"]
      audience_required = [local.entra_api_id]
      client_id         = [local.entra_api_id]
      cache_tokens_salt = "ai-gateway" # required, but unused: this gateway never requests tokens

      # Take the token from the Authorization header only
      bearer_token_param_type = ["header"]
      hide_credentials        = true

      # The app ID in the token (azp) must match the custom_id of a consumer
      consumer_claims   = [["azp"]]
      consumer_by       = ["custom_id"]
      consumer_optional = false
    }
  }
}

resource "konnect_ai_gateway_consumer" "caller" {
  for_each = local.callers

  gateway_id   = konnect_ai_gateway.main.id
  name         = each.key
  display_name = each.key
  custom_id    = each.value
  type         = "oauth"
}

# --- Model: what callers ask for ---

# Apps use the name "chat" and never see the real model
resource "konnect_ai_gateway_model" "chat" {
  gateway_id = konnect_ai_gateway.main.id

  model = {
    name         = "chat"
    display_name = "Chat"
    enabled      = true
    capabilities = ["generate"]
    formats      = [{ type = "openai" }]
    policies     = []

    access = {
      auth_strategies = [konnect_ai_gateway_auth_strategy.entra.openid_connect.name]
    }

    config = {
      route = {
        paths = ["/v1"]
        model = {
          body_param = "model"
          values     = ["chat"]
        }
      }
    }

    targets = [{
      name     = "gemini-4-hydrogen"
      provider = konnect_ai_gateway_model_provider.gemini.gemini.name
      config = {
        gemini = {
          max_tokens = 4096 # the most one answer may use, including the model's thinking
        }
      }
    }]
  }
}

# --- Outputs ---

# Save as endpoints.<region>.env, which Docker Compose passes to that region's gateway
output "endpoints" {
  value = <<-EOT
    KONG_CLUSTER_CONTROL_PLANE=${local.control_plane}:443
    KONG_CLUSTER_SERVER_NAME=${local.control_plane}
    KONG_CLUSTER_TELEMETRY_ENDPOINT=${local.telemetry}:443
    KONG_CLUSTER_TELEMETRY_SERVER_NAME=${local.telemetry}
  EOT
}

locals {
  control_plane = trimsuffix(trimprefix(konnect_ai_gateway.main.endpoints.configuration, "https://"), ":443")
  telemetry     = trimsuffix(trimprefix(konnect_ai_gateway.main.endpoints.telemetry, "https://"), ":443")
}
