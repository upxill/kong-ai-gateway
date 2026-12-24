# The companies that run the models, and references to their keys. The keys themselves are never here.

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

# Kong has no Groq or NVIDIA type, but both use the OpenAI format. Their addresses are below.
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

locals {
  # The providers that teams may choose from.
  # "confidential" says whether confidential data may be sent to that company.
  approved_providers = {
    gemini = {
      name         = konnect_ai_gateway_model_provider.gemini.gemini.name
      confidential = false
    }
    groq = {
      name         = konnect_ai_gateway_model_provider.groq.openai.name
      url          = "https://api.groq.com/openai/v1/chat/completions"
      confidential = false
    }
    nvidia = {
      name         = konnect_ai_gateway_model_provider.nvidia.openai.name
      url          = "https://integrate.api.nvidia.com/v1/chat/completions"
      confidential = false
    }
  }
}
