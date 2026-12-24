# Checks every question to a model against the patterns in guardrails.yaml, before it reaches a provider.
# One policy for the whole gateway, so new models are covered without naming it.
locals {
  guardrail_config = {
    deny_patterns = flatten([for group in yamldecode(file("${path.module}/guardrails.yaml")) : values(group)])
    # What the user writes and what tools return, in the whole conversation. Not the app's own instructions,
    # because those often quote an attack in order to refuse it.
    message_selection = { user = {}, tool_result = {} }
    rejection_mode    = "none" # HTTP 400, without showing the pattern
  }
}

resource "terraform_data" "guardrail_config" {
  input = sha256(jsonencode(local.guardrail_config))
}

resource "konnect_ai_gateway_policy" "guardrail" {
  gateway_id   = konnect_ai_gateway.main.id
  name         = "guardrail-patterns"
  display_name = "Block secrets, card numbers and known attacks"
  type         = "ai-prompt-guard"
  global       = true
  config       = jsonencode(local.guardrail_config)

  # Only for models. MCP servers and agents do not send chat messages. No model can have an address like these.
  condition = "!http.path.startsWith(\"/mcp/\") && !http.path.startsWith(\"/agents/\")"

  # Konnect fills in every other setting when it returns this, see main.tf. So a changed pattern replaces the policy.
  lifecycle {
    ignore_changes       = [config]
    replace_triggered_by = [terraform_data.guardrail_config]
  }
}
