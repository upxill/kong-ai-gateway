# Models that app teams ask for. Each file in models/ becomes one model at /<file name>/v1.
# Files that start with "_" are ignored. The default model, chat, is in main.tf.
locals {
  model_files = [for name in fileset("${path.module}/../models", "*.yaml") : name if !startswith(name, "_")]
  models = {
    for name in local.model_files :
    trimsuffix(name, ".yaml") => yamldecode(file("${path.module}/../models/${name}"))
  }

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

resource "konnect_ai_gateway_model" "by_name" {
  for_each   = local.models
  gateway_id = konnect_ai_gateway.main.id

  model = {
    name         = each.key
    display_name = try(each.value.description, each.key)
    enabled      = true
    capabilities = ["generate"]
    formats      = [{ type = "openai" }]
    policies     = [konnect_ai_gateway_policy.remove_caller_token.name]
    labels       = { data = try(each.value.data, "unknown") }

    access = {
      auth_strategies = [konnect_ai_gateway_auth_strategy.entra.openid_connect.name]
      acls            = { allow = [for caller in try(each.value.callers, []) : "app-${caller}"] }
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

    # One target per version. Kong does not accept a weight of 0, so those are left out.
    targets = [
      for version in try(each.value.versions, []) : {
        name     = try(version.model, "")
        provider = try(local.approved_providers[each.value.provider].name, "")
        weight   = version.share
        config = {
          gemini = try(each.value.provider, "") != "gemini" ? null : {
            max_tokens = try(each.value.max_tokens, 0)
          }
          # Groq and NVIDIA use the OpenAI format, at their own address
          openai = try(each.value.provider, "") == "gemini" ? null : {
            max_tokens   = try(each.value.max_tokens, 0)
            upstream_url = try(local.approved_providers[each.value.provider].url, "")
          }
        }
      } if try(version.share > 0, false)
    ]
  }

  # The apps must be in their groups before a model asks for the group
  depends_on = [konnect_ai_gateway_consumer_group_member.app]

  # The rules for the files. A broken rule stops the plan with its message.
  lifecycle {
    precondition {
      condition     = can(regex("^[a-z][a-z0-9-]{1,40}$", each.key)) && !contains(["chat", "mcp", "v1"], each.key)
      error_message = "models/${each.key}.yaml: the file name may only have small letters, digits and dashes, and not be chat, mcp or v1."
    }
    precondition {
      condition = try(
        length(setsubtract(keys(each.value), ["owner", "description", "provider", "data", "max_tokens", "callers", "versions"])) == 0 &&
        alltrue([for version in try(each.value.versions, []) : length(setsubtract(keys(version), ["model", "share"])) == 0]),
        false
      )
      error_message = "models/${each.key}.yaml: it has a field that is not in models/_template.yaml. Check the spelling."
    }
    precondition {
      condition     = can(regex("^[^@ ]+@[^@ ]+[.][^@ ]+$", each.value.owner))
      error_message = "models/${each.key}.yaml: owner must be an email address."
    }
    precondition {
      condition     = try(contains(keys(local.approved_providers), each.value.provider), false)
      error_message = "models/${each.key}.yaml: provider must be one of: ${join(", ", keys(local.approved_providers))}."
    }
    precondition {
      condition = try(
        alltrue([for version in each.value.versions : can(regex("^[A-Za-z0-9][A-Za-z0-9._/:-]+$", version.model))]) &&
        length(distinct(each.value.versions[*].model)) == length(each.value.versions),
        false
      )
      error_message = "models/${each.key}.yaml: versions must list the provider's name of each model, each once."
    }
    precondition {
      condition = try(
        alltrue([for version in each.value.versions : version.share >= 0 && floor(version.share) == version.share]) &&
        sum(each.value.versions[*].share) == 100,
        false
      )
      error_message = "models/${each.key}.yaml: every version needs a share, a whole number of percent, and the shares must add up to 100."
    }
    precondition {
      condition     = try(contains(["public", "internal", "confidential"], each.value.data), false)
      error_message = "models/${each.key}.yaml: data must be public, internal or confidential."
    }
    precondition {
      condition     = try(each.value.data != "confidential" || local.approved_providers[each.value.provider].confidential, false)
      error_message = "models/${each.key}.yaml: this provider is not approved for confidential data."
    }
    precondition {
      condition     = try(each.value.max_tokens >= 1 && each.value.max_tokens <= 4096, false)
      error_message = "models/${each.key}.yaml: max_tokens must be from 1 to 4096."
    }
    precondition {
      condition     = try(length(each.value.callers) > 0 && alltrue([for caller in each.value.callers : contains(keys(local.callers), caller)]), false)
      error_message = "models/${each.key}.yaml: callers must name at least one app, and each must be registered in terraform/main.tf."
    }
  }
}
