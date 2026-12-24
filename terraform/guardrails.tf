# Checks every question to a model against the patterns in guardrails.yaml, before it reaches a provider.
# One policy for the whole gateway, so new models are covered without naming it.
locals {
  # When these policies run. MCP servers and agents do not send chat messages, and no model can have such an address.
  models_only = "!http.path.startsWith(\"/mcp/\") && !http.path.startsWith(\"/agents/\")"

  guardrail_patterns = flatten([for group in yamldecode(file("${path.module}/guardrails.yaml")) : values(group)])

  guardrail_config = {
    # Kong takes 10 patterns of 500 characters at most, so several from the file are joined with "|", which means "or"
    deny_patterns = [
      for part in chunklist(local.guardrail_patterns, ceil(length(local.guardrail_patterns) / 10)) :
      join("|", [for pattern in part : "(?:${pattern})"])
    ]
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

  condition = local.models_only

  # Konnect fills in every other setting when it returns this, see login.tf. So a changed pattern replaces the policy.
  lifecycle {
    ignore_changes       = [config]
    replace_triggered_by = [terraform_data.guardrail_config]

    precondition {
      condition     = alltrue([for pattern in local.guardrail_config.deny_patterns : length(pattern) <= 500])
      error_message = "terraform/guardrails.yaml: Kong takes 500 characters at most for each joined pattern. Shorten the longest ones."
    }
  }
}
