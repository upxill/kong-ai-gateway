# Models that app teams ask for. Each file in models/ holds one model with all its versions:
#   /<file name>/v1             the default version
#   /<file name>-<version>/v1   always that version
# Files that start with "_" are ignored. The default model, chat, is in main.tf.
locals {
  model_files = [for name in fileset("${path.module}/../models", "*.yaml") : name if !startswith(name, "_")]
  models = {
    for name in local.model_files :
    trimsuffix(name, ".yaml") => yamldecode(file("${path.module}/../models/${name}"))
  }

  # Every name an app can ask for, with the file it comes from and the real model behind it
  model_names = flatten([
    for name, file in local.models : concat(
      [{ name = name, file = name, version = "${name}-${try(file.default, "")}", real_model = try(file.versions[file.default].model, ""), settings = file }],
      [for key, version in try(file.versions, {}) : { name = "${name}-${key}", file = name, version = "${name}-${key}", real_model = try(version.model, ""), settings = file }]
    )
  ])

  # Tokens a minute for each app, for each version and for the default model chat
  token_limits = merge({ chat = 10000 }, [
    for name, file in local.models : { for key, version in try(file.versions, {}) : "${name}-${key}" => try(tonumber(version.tokens_per_minute), 0) }
  ]...)

  # The providers that teams may choose from. Their keys are set up in main.tf.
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

# Kong gives access to a model by group, so each app has a group of its own
resource "konnect_ai_gateway_consumer_group" "app" {
  for_each     = local.callers
  gateway_id   = konnect_ai_gateway.main.id
  name         = "app-${each.key}"
  display_name = "App ${each.key}"
}

resource "konnect_ai_gateway_consumer_group_member" "app" {
  for_each          = local.callers
  gateway_id        = konnect_ai_gateway.main.id
  consumer_group_id = konnect_ai_gateway_consumer_group.app[each.key].id
  consumer_id       = konnect_ai_gateway_consumer.caller[each.key].id

  # When an app is removed: first take it off the models, then delete it
  lifecycle {
    create_before_destroy = true
  }
}

# The token limit of each version. Kong checks it before a request, and counts the tokens after the answer, so the
# last answer can go over it. Both regions count in the same Redis.
resource "konnect_ai_gateway_policy" "token_limit" {
  for_each     = { for version, limit in local.token_limits : "${version}-${limit}-a-minute" => { version = version, limit = limit } }
  gateway_id   = konnect_ai_gateway.main.id
  name         = "tokens-${each.key}"
  display_name = "${each.value.limit} tokens a minute for each app, ${each.value.version}"
  type         = "ai-rate-limiting-advanced"

  config = jsonencode({
    # The count belongs to the version. Its default and its own address share it.
    namespace = "tokens-a-minute-${each.value.version}"
    strategy  = "redis"
    # Each gateway decides by its own memory, and exchanges the counts with Redis every second. With 0 it would
    # write at once, but only learn what the other region used after an answer of its own.
    sync_rate = 1
    redis     = { host = "redis", port = 6379 }
    policies = [{
      # Each app has its own count, by its Entra client ID. Its internal ID differs between the regions,
      # so counting by that would give an app its limit twice.
      match  = [{ type = "consumer", key = "custom_id", partition_by = true }]
      limits = [{ limit = each.value.limit, window_size = 60, tokens_count_strategy = "total_tokens" }]
    }]
  })

  # Konnect fills in every other setting when it returns this, see main.tf. A new limit is a new policy,
  # and the models move to it before the old one is deleted.
  lifecycle {
    ignore_changes        = [config]
    create_before_destroy = true
  }
}

resource "konnect_ai_gateway_model" "by_name" {
  for_each   = { for name in distinct(local.model_names[*].name) : name => [for item in local.model_names : item if item.name == name][0] }
  gateway_id = konnect_ai_gateway.main.id

  model = {
    name         = each.key
    display_name = each.key == each.value.file ? try(each.value.settings.description, each.key) : each.key
    enabled      = true
    capabilities = ["generate"]
    formats      = [{ type = "openai" }]
    policies     = compact([try(local.token_limit_names[each.value.version], "")])
    labels       = { data = try(each.value.settings.data, "unknown") }

    access = {
      auth_strategies = [konnect_ai_gateway_auth_strategy.entra.openid_connect.name]
      acls            = { allow = [for caller in try(each.value.settings.callers, []) : "app-${caller}"] }
    }

    config = {
      route = {
        paths = ["/${each.key}/v1"]
        model = {
          body_param = "model"
          values     = [each.key]
        }
      }
    }

    targets = [{
      name     = each.value.real_model
      provider = try(local.approved_providers[each.value.settings.provider].name, "")
      config = {
        gemini = try(each.value.settings.provider, "") != "gemini" ? null : {
          max_tokens = try(each.value.settings.max_tokens, 0)
        }
        # Groq and NVIDIA use the OpenAI format, at their own address
        openai = try(each.value.settings.provider, "") == "gemini" ? null : {
          max_tokens   = try(each.value.settings.max_tokens, 0)
          upstream_url = try(local.approved_providers[each.value.settings.provider].url, "")
        }
      }
    }]
  }

  # The apps must be in their groups before a model asks for the group, and the policy for everything comes first
  depends_on = [konnect_ai_gateway_consumer_group_member.app, konnect_ai_gateway_policy.remove_token_everywhere, konnect_ai_gateway_policy.guardrail, konnect_ai_gateway_policy.personal_data, konnect_ai_gateway_policy.company_rules]

  # The rules for the files. A broken rule stops the plan with its message.
  lifecycle {
    precondition {
      condition     = can(regex("^[a-z][a-z0-9-]{1,40}$", each.value.file)) && !contains(["chat", "mcp", "agents", "v1"], each.value.file)
      error_message = "models/${each.value.file}.yaml: the file name may only have small letters, digits and dashes, and not be chat, mcp, agents or v1."
    }
    precondition {
      condition     = try(length(setsubtract(keys(each.value.settings), ["owner", "description", "provider", "data", "max_tokens", "callers", "default", "versions"])) == 0, false)
      error_message = "models/${each.value.file}.yaml: it has a field that is not in models/_template.yaml. Check the spelling."
    }
    precondition {
      condition     = can(regex("^[^@ ]+@[^@ ]+[.][^@ ]+$", each.value.settings.owner))
      error_message = "models/${each.value.file}.yaml: owner must be an email address."
    }
    precondition {
      condition     = try(contains(keys(local.approved_providers), each.value.settings.provider), false)
      error_message = "models/${each.value.file}.yaml: provider must be one of: ${join(", ", keys(local.approved_providers))}."
    }
    precondition {
      condition = try(
        length(each.value.settings.versions) > 0 &&
        alltrue([for key, version in each.value.settings.versions : can(regex("^[a-z0-9][a-z0-9-]{0,30}$", key)) && can(regex("^[A-Za-z0-9][A-Za-z0-9._/:-]+$", version.model)) && length(setsubtract(keys(version), ["model", "tokens_per_minute"])) == 0]),
        false
      )
      error_message = "models/${each.value.file}.yaml: list at least one version with its model and tokens_per_minute. Its name may only have small letters, digits and dashes."
    }
    precondition {
      condition     = try(alltrue([for version in each.value.settings.versions : version.tokens_per_minute >= 500 && version.tokens_per_minute <= 100000 && floor(version.tokens_per_minute) == version.tokens_per_minute]), false)
      error_message = "models/${each.value.file}.yaml: tokens_per_minute of every version must be a whole number from 500 to 100000."
    }
    precondition {
      condition     = try(contains(keys(each.value.settings.versions), tostring(each.value.settings.default)), false)
      error_message = "models/${each.value.file}.yaml: default must be one of the versions in the file."
    }
    precondition {
      condition     = length([for item in local.model_names : item if item.name == each.key]) == 1
      error_message = "The model name ${each.key} is used twice. Rename a file in models/ or a version."
    }
    precondition {
      condition     = try(contains(["public", "internal", "confidential"], each.value.settings.data), false)
      error_message = "models/${each.value.file}.yaml: data must be public, internal or confidential."
    }
    precondition {
      condition     = try(each.value.settings.data != "confidential" || local.approved_providers[each.value.settings.provider].confidential, false)
      error_message = "models/${each.value.file}.yaml: this provider is not approved for confidential data."
    }
    precondition {
      condition     = try(each.value.settings.max_tokens >= 1 && each.value.settings.max_tokens <= 4096, false)
      error_message = "models/${each.value.file}.yaml: max_tokens must be from 1 to 4096."
    }
    precondition {
      condition     = try(length(each.value.settings.callers) > 0 && alltrue([for caller in each.value.settings.callers : contains(keys(local.callers), caller)]), false)
      error_message = "models/${each.value.file}.yaml: callers must name at least one app, and each must be registered in terraform/main.tf."
    }
  }
}

locals {
  # The token limit of each version. Give a model or an agent one policy only: Konnect does not keep the order of
  # several, which looks like a change after every deployment.
  token_limit_names = {
    for version, limit in local.token_limits :
    version => konnect_ai_gateway_policy.token_limit["${version}-${limit}-a-minute"].name
  }
}
