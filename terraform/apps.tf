# The apps that may call the gateway. Each file in apps/ registers one app of Entra ID under its file name.
# Files that start with "_" are ignored.
locals {
  app_files = [for name in fileset("${path.module}/../apps", "*.yaml") : name if !startswith(name, "_")]
  apps = {
    for name in local.app_files :
    trimsuffix(name, ".yaml") => yamldecode(file("${path.module}/../apps/${name}"))
  }

  # name = application (client) ID
  callers = { for name, app in local.apps : name => try(app.client_id, "") }
}

resource "konnect_ai_gateway_consumer" "caller" {
  for_each = local.callers

  gateway_id   = konnect_ai_gateway.main.id
  name         = each.key
  display_name = each.key
  custom_id    = each.value
  type         = "oauth"

  # The rules for the files. A broken rule stops the plan with its message.
  lifecycle {
    precondition {
      condition     = can(regex("^[a-z][a-z0-9-]{1,40}$", each.key))
      error_message = "apps/${each.key}.yaml: the file name may only have small letters, digits and dashes."
    }
    # Access lists hold names of apps and of groups. An app with the name of a group would get its rights.
    precondition {
      condition     = each.key != "nobody" && !startswith(each.key, "app-")
      error_message = "apps/${each.key}.yaml: the name may not be nobody or start with app-, because groups have these names."
    }
    precondition {
      condition     = try(length(setsubtract(keys(local.apps[each.key]), ["owner", "description", "client_id"])) == 0, false)
      error_message = "apps/${each.key}.yaml: it has a field that is not in apps/_template.yaml. Check the spelling."
    }
    precondition {
      condition     = can(regex("^[^@ ]+@[^@ ]+[.][^@ ]+$", local.apps[each.key].owner))
      error_message = "apps/${each.key}.yaml: owner must be an email address."
    }
    precondition {
      condition     = can(regex("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$", each.value)) && each.value != "00000000-0000-0000-0000-000000000000"
      error_message = "apps/${each.key}.yaml: client_id must be the application (client) ID from Entra ID, in small letters."
    }
    precondition {
      condition     = length([for id in values(local.callers) : id if id == each.value]) == 1
      error_message = "apps/${each.key}.yaml: another file in apps/ has the same client_id."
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
