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

# --- Providers: who runs the models ---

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

# Kong has no Groq or NVIDIA type, but both use the OpenAI format. Their addresses are in models.tf.
resource "konnect_ai_gateway_model_provider" "groq" {
  gateway_id = konnect_ai_gateway.main.id

  openai = {
    name         = "groq"
    display_name = "Groq"
    config = {
      auth = {
        # Directly under auth here. Only the gemini type has "basic" in between, and Terraform ignores it silently.
        headers = [{
          name = "Authorization"
          # Each gateway reads its variable AI_GROQ_AUTH, which holds "Bearer <key>"
          value = "{vault://${konnect_ai_gateway_vault.environment.env.name}/groq-auth}"
        }]
      }
    }
  }
}

resource "konnect_ai_gateway_model_provider" "nvidia" {
  gateway_id = konnect_ai_gateway.main.id

  openai = {
    name         = "nvidia"
    display_name = "NVIDIA"
    config = {
      auth = {
        # Directly under auth here. Only the gemini type has "basic" in between, and Terraform ignores it silently.
        headers = [{
          name = "Authorization"
          # Each gateway reads its variable AI_NVIDIA_AUTH, which holds "Bearer <key>"
          value = "{vault://${konnect_ai_gateway_vault.environment.env.name}/nvidia-auth}"
        }]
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
    kong-api    = "f23750c7-ecd1-4ab7-b9cd-18b340dd67eb"
    reports-app = "6763401a-61a3-4ab9-8157-e03daa93a9a4" # in no file on purpose, see test-access.sh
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

# The login puts the caller's token back on the request after checking it, even with hide_credentials.
# These take it off again, so it never reaches a provider, a server or an agent. Kong runs them after the login,
# and before it adds the provider's own key.
# The first one is for everything, so that nothing can miss it. The MCP servers name the second one themselves.
resource "konnect_ai_gateway_policy" "remove_token_everywhere" {
  gateway_id   = konnect_ai_gateway.main.id
  name         = "remove-caller-token-everywhere"
  display_name = "Remove the caller's token, everywhere"
  type         = "request-transformer"
  global       = true
  config       = jsonencode({ remove = { headers = ["Authorization"] } })

  # Konnect fills in every other setting when it returns this, which would look like a change each time.
  # So edits to config are not applied: rename the policy instead. ci/check_plan.py checks what Konnect really has.
  lifecycle {
    ignore_changes = [config]
  }
}

resource "konnect_ai_gateway_policy" "remove_caller_token" {
  gateway_id   = konnect_ai_gateway.main.id
  name         = "remove-caller-token"
  display_name = "Remove the caller's token"
  type         = "request-transformer"
  config       = jsonencode({ remove = { headers = ["Authorization"] } })

  lifecycle {
    ignore_changes = [config]
  }
}

# --- Models: what callers ask for ---

# The default model, at /v1. Every registered app may use it.
# All other models come from the files in models/, see models.tf.
# max_tokens is the most one answer may use, including the model's thinking.
resource "konnect_ai_gateway_model" "chat" {
  gateway_id = konnect_ai_gateway.main.id

  model = {
    name         = "chat"
    display_name = "Chat"
    enabled      = true
    capabilities = ["generate"]
    formats      = [{ type = "openai" }]
    policies     = [local.token_limit_names["chat"]] # its token limit is in models.tf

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
          max_tokens = 4096
        }
      }
    }]
  }

  # First the policies for everything, then the models
  depends_on = [konnect_ai_gateway_policy.remove_token_everywhere, konnect_ai_gateway_policy.guardrail, konnect_ai_gateway_policy.personal_data, konnect_ai_gateway_policy.company_rules]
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
