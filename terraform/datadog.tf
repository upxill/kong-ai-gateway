# Sends one log entry for every request to Datadog: which app, which model, how many tokens, what it cost, how it ended.
# Kong sends it directly, without a Datadog agent. If Datadog cannot be reached, requests are answered as usual.
locals {
  # From the address of your Datadog page: datadoghq.com, us3.datadoghq.com, us5.datadoghq.com, datadoghq.eu, ...
  datadog_site = "datadoghq.com"

  datadog_config = {
    http_endpoint = "https://http-intake.logs.${local.datadog_site}/api/v2/logs?ddsource=kong&service=ai-gateway&ddtags=env:local,region:${local.region}"
    method        = "POST"
    content_type  = "application/json"
    # A reference, not the key: each gateway reads its variable AI_DATADOG_API_KEY
    headers = { "DD-API-KEY" = "{vault://${konnect_ai_gateway_vault.environment.env.name}/datadog-api-key}" }
    queue   = { max_batch_size = 20, max_coalescing_delay = 5 }

    # Left out before it is sent, because it can be private. Questions and answers are never in the log.
    custom_fields_by_lua = {
      "client_ip"           = "return nil"
      "request.headers"     = "return nil"
      "request.querystring" = "return nil"
      "response.headers"    = "return nil"
      "ai.proxy.payload"    = "return nil"
      # Kong's own "service" would replace the name that Datadog shows
      "service" = "return 'ai-gateway'"
    }
  }
}

resource "terraform_data" "datadog_config" {
  input = sha256(jsonencode(local.datadog_config))
}

resource "konnect_ai_gateway_policy" "datadog" {
  gateway_id   = konnect_ai_gateway.main.id
  name         = "log-to-datadog"
  display_name = "Log every request to Datadog, without its content"
  type         = "http-log"
  global       = true # models, MCP servers and agents
  config       = jsonencode(local.datadog_config)

  # Konnect fills in every other setting when it returns this, see login.tf. So a changed setting replaces the policy.
  lifecycle {
    ignore_changes       = [config]
    replace_triggered_by = [terraform_data.datadog_config]
  }
}
