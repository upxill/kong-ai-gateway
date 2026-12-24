# Adds the rules in company-rules.yaml to the start of every conversation with a model.
# One policy for the whole gateway, so new models are covered without naming it.
locals {
  company_rules = yamldecode(file("${path.module}/company-rules.yaml")).rules

  # One message, because some providers accept only one with instructions
  company_rules_config = {
    prompts = {
      prepend = [{
        role    = "system"
        content = "Company rules:\n${join("\n", [for rule in local.company_rules : "- ${rule}"])}"
      }]
    }
  }
}

resource "terraform_data" "company_rules_config" {
  input = sha256(jsonencode(local.company_rules_config))
}

resource "konnect_ai_gateway_policy" "company_rules" {
  gateway_id   = konnect_ai_gateway.main.id
  name         = "company-rules"
  display_name = "Add the company rules to every question"
  type         = "ai-prompt-decorator"
  global       = true
  config       = jsonencode(local.company_rules_config)
  condition    = local.models_only

  # Konnect fills in every other setting when it returns this, see login.tf. So a changed rule replaces the policy.
  lifecycle {
    ignore_changes       = [config]
    replace_triggered_by = [terraform_data.company_rules_config]

    precondition {
      condition     = length(local.company_rules_config.prompts.prepend[0].content) <= 500
      error_message = "terraform/company-rules.yaml: the rules may have 500 characters together. Every question pays for them."
    }
  }
}
