# MCP servers of the app teams. Each file in mcp/ becomes one server at /mcp/<file name>.
# Files that start with "_" are ignored.
locals {
  mcp_files = [for name in fileset("${path.module}/../mcp", "*.yaml") : name if !startswith(name, "_")]
  mcp_servers = {
    for name in local.mcp_files :
    trimsuffix(name, ".yaml") => yamldecode(file("${path.module}/../mcp/${name}"))
  }

  # Servers in this Docker network. Only these may use HTTP.
  mcp_local_hosts = ["mcp-everything"]
}

# A group without members. Allowing only this group means that nobody is allowed.
resource "konnect_ai_gateway_consumer_group" "nobody" {
  gateway_id   = konnect_ai_gateway.main.id
  name         = "nobody"
  display_name = "Nobody"
}

resource "konnect_ai_gateway_mcp_server" "team" {
  for_each   = local.mcp_servers
  gateway_id = konnect_ai_gateway.main.id

  passthrough_listener = {
    name         = each.key
    display_name = try(each.value.description, each.key)
    enabled      = true
    policies     = [konnect_ai_gateway_policy.remove_caller_token.name]
    labels       = { data = try(each.value.data, "unknown") }

    config = {
      url   = try(each.value.url, "")
      route = { paths = ["/mcp/${each.key}"] }
      logging = {
        audits   = true  # who used which tool
        payloads = false # not what they sent, which may be private
      }
    }

    access = {
      consumer = {
        auth_strategies = [konnect_ai_gateway_auth_strategy.entra.openid_connect.name]
        # Every tool is blocked, unless it is listed below
        default_tool_acls = { allow = [konnect_ai_gateway_consumer_group.nobody.name] }
      }
    }

    tools = [
      for tool in try(each.value.tools, []) : {
        name   = tool.name
        access = { acls = { allow = try(tool.callers, each.value.callers) } }
      }
    ]

    rate_limiting = {
      limits = [{
        method      = "tools/call"
        limit       = try(each.value.limit_per_minute, 0)
        window_size = 60
      }]
    }
  }

  depends_on = [konnect_ai_gateway_consumer.caller]

  # The rules for the files. A broken rule stops the plan with its message.
  lifecycle {
    precondition {
      condition     = can(regex("^[a-z][a-z0-9-]{1,40}$", each.key))
      error_message = "mcp/${each.key}.yaml: the file name may only have small letters, digits and dashes."
    }
    precondition {
      condition = try(
        length(setsubtract(keys(each.value), ["owner", "description", "url", "data", "limit_per_minute", "callers", "tools"])) == 0 &&
        alltrue([for tool in try(each.value.tools, []) : length(setsubtract(keys(tool), ["name", "access", "callers"])) == 0]),
        false
      )
      error_message = "mcp/${each.key}.yaml: it has a field that is not in mcp/_template.yaml. Check the spelling."
    }
    precondition {
      condition     = can(regex("^[^@ ]+@[^@ ]+[.][^@ ]+$", each.value.owner))
      error_message = "mcp/${each.key}.yaml: owner must be an email address."
    }
    precondition {
      condition     = try(contains(["public", "internal", "confidential"], each.value.data), false)
      error_message = "mcp/${each.key}.yaml: data must be public, internal or confidential."
    }
    precondition {
      condition = (
        can(regex("^https://[a-z0-9-]+([.][a-z0-9-]+)*[.][a-z]{2,}(:[0-9]+)?(/[^@ ]*)?$", each.value.url)) ||
        try(contains(local.mcp_local_hosts, regex("^http://([a-z0-9-]+):[0-9]+/", each.value.url)[0]), false)
      )
      error_message = "mcp/${each.key}.yaml: url must start with https:// and use a host name, not an IP address."
    }
    precondition {
      condition     = try(each.value.limit_per_minute >= 1 && each.value.limit_per_minute <= 600, false)
      error_message = "mcp/${each.key}.yaml: limit_per_minute must be from 1 to 600."
    }
    precondition {
      condition     = try(length(each.value.tools) > 0 && length(distinct(each.value.tools[*].name)) == length(each.value.tools), false)
      error_message = "mcp/${each.key}.yaml: list at least one tool, and each tool once."
    }
    precondition {
      condition     = try(alltrue([for tool in each.value.tools : contains(["read", "write"], tool.access)]), false)
      error_message = "mcp/${each.key}.yaml: access of every tool must be read or write."
    }
    precondition {
      condition     = try(alltrue([for tool in each.value.tools : can(tool.callers[0]) || (tool.access != "write" && !can(tool.callers))]), false)
      error_message = "mcp/${each.key}.yaml: a tool with write access needs its own list of callers, and no list may be empty."
    }
    precondition {
      condition = try(
        length(each.value.callers) > 0 &&
        alltrue([for caller in concat(each.value.callers, flatten([for tool in each.value.tools : try(tool.callers, [])])) : contains(keys(local.callers), caller)]),
        false
      )
      error_message = "mcp/${each.key}.yaml: callers must name at least one app, and each must be registered in terraform/main.tf."
    }
  }
}
