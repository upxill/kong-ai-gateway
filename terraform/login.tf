# How callers log in: with an access token from Entra ID, which never leaves the gateway

locals {
  settings        = yamldecode(file("${path.module}/../settings.yaml"))
  entra_tenant_id = local.settings.entra_tenant_id
  entra_api_id    = local.settings.entra_api_id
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
