# Hides personal data in every question to a model, before it reaches a provider, and puts it back in the answer.
# The container "pii" in compose.yaml finds it, so it must run first. Without it, the models refuse every question.
locals {
  personal_data_config = {
    # "general" would add names, but always together with places and organizations
    anonymize        = ["email", "phone"]
    host             = "pii"
    port             = 8080
    redact_type      = "placeholder" # PLACEHOLDER0 and so on
    recover_redacted = true          # puts the real values back in the answer. Turns streaming off.
    stop_on_error    = true          # refuses the question instead of sending it as it is
    # Never write the hidden values to a log
    skip_logging_sanitized_items = true
    # The whole conversation, because earlier answers hold the real values again
    message_selection = { user = {}, system = {}, assistant = {}, tool_call = {}, tool_result = {} }
    # Long texts are checked in parts. Without this, one that is too long is refused.
    chunking = { enabled = true }
  }
}

resource "terraform_data" "personal_data_config" {
  input = sha256(jsonencode(local.personal_data_config))
}

resource "konnect_ai_gateway_policy" "personal_data" {
  gateway_id   = konnect_ai_gateway.main.id
  name         = "hide-personal-data"
  display_name = "Hide emails and phone numbers"
  type         = "ai-sanitizer"
  global       = true
  config       = jsonencode(local.personal_data_config)
  condition    = local.models_only

  # Konnect fills in every other setting when it returns this, see login.tf. So a changed setting replaces the policy.
  lifecycle {
    ignore_changes       = [config]
    replace_triggered_by = [terraform_data.personal_data_config]
  }
}
