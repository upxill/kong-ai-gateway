# A2A agents of the app teams. Each file in agents/ becomes one agent at /agents/<file name>.
# Files that start with "_" are ignored.
locals {
  agent_files = [for name in fileset("${path.module}/../agents", "*.yaml") : name if !startswith(name, "_")]
  agents = {
    for name in local.agent_files :
    trimsuffix(name, ".yaml") => yamldecode(file("${path.module}/../agents/${name}"))
  }
}

# Agents have no limit setting of their own, so each limit in use is a policy
resource "konnect_ai_gateway_policy" "agent_limit" {
  for_each     = toset([for agent in local.agents : tostring(try(agent.limit_per_minute, 0))])
  gateway_id   = konnect_ai_gateway.main.id
  name         = "limit-${each.key}-per-minute"
  display_name = "${each.key} calls a minute for each app"
  type         = "rate-limiting"
  config       = jsonencode({ minute = tonumber(each.key), limit_by = "consumer", policy = "local" })

  # Konnect fills in every other setting when it returns this, see main.tf. A new limit is a new policy,
  # and the agents move to it before the old one is deleted.
  lifecycle {
    ignore_changes        = [config]
    create_before_destroy = true
  }
}

resource "konnect_ai_gateway_agent" "team" {
  for_each   = local.agents
  gateway_id = konnect_ai_gateway.main.id

  name         = each.key
  display_name = try(each.value.description, each.key)
  type         = "a2a"
  enabled      = true
  labels       = { data = try(each.value.data, "unknown"), access = try(each.value.access, "unknown") }

  access = {
    auth_strategies = [konnect_ai_gateway_auth_strategy.entra.openid_connect.name]
    acls            = { allow = [for caller in try(each.value.callers, []) : "app-${caller}"] }
  }

  config = {
    url     = try(each.value.url, "")
    route   = { paths = ["/agents/${each.key}"] }
    logging = { payloads = false } # not what they sent, which may be private
  }

  # Konnect returns policies sorted by their ID. Any other order would look like a change each time.
  policies = [
    for id in sort([konnect_ai_gateway_policy.remove_caller_token.id, konnect_ai_gateway_policy.agent_limit[tostring(try(each.value.limit_per_minute, 0))].id]) :
    id == konnect_ai_gateway_policy.remove_caller_token.id ? konnect_ai_gateway_policy.remove_caller_token.name : konnect_ai_gateway_policy.agent_limit[tostring(try(each.value.limit_per_minute, 0))].name
  ]

  # The apps must be in their groups before an agent asks for the group
  depends_on = [konnect_ai_gateway_consumer_group_member.app]

  # The rules for the files. A broken rule stops the plan with its message.
  lifecycle {
    precondition {
      condition     = can(regex("^[a-z][a-z0-9-]{1,40}$", each.key))
      error_message = "agents/${each.key}.yaml: the file name may only have small letters, digits and dashes."
    }
    precondition {
      condition     = try(length(setsubtract(keys(each.value), ["owner", "description", "url", "data", "access", "limit_per_minute", "callers"])) == 0, false)
      error_message = "agents/${each.key}.yaml: it has a field that is not in agents/_template.yaml. Check the spelling."
    }
    precondition {
      condition     = can(regex("^[^@ ]+@[^@ ]+[.][^@ ]+$", each.value.owner))
      error_message = "agents/${each.key}.yaml: owner must be an email address."
    }
    precondition {
      condition     = can(regex("^https://[a-z0-9-]+([.][a-z0-9-]+)*[.][a-z]{2,}(:[0-9]+)?(/[^@ ?#]*)?$", each.value.url))
      error_message = "agents/${each.key}.yaml: url must start with https:// and use a host name, not an IP address."
    }
    precondition {
      condition     = try(contains(["public", "internal", "confidential"], each.value.data), false)
      error_message = "agents/${each.key}.yaml: data must be public, internal or confidential."
    }
    precondition {
      condition     = try(contains(["read", "write"], each.value.access), false)
      error_message = "agents/${each.key}.yaml: access must be read, or write if the agent can change, send or buy something."
    }
    precondition {
      condition     = try(each.value.limit_per_minute >= 1 && each.value.limit_per_minute <= 600 && floor(each.value.limit_per_minute) == each.value.limit_per_minute, false)
      error_message = "agents/${each.key}.yaml: limit_per_minute must be a whole number from 1 to 600."
    }
    precondition {
      condition     = try(length(each.value.callers) > 0 && alltrue([for caller in each.value.callers : contains(keys(local.callers), caller)]), false)
      error_message = "agents/${each.key}.yaml: callers must name at least one app, and each must be registered in terraform/main.tf."
    }
  }
}
