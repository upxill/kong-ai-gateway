# Operations

[Back to the README](../README.md)

| Task | How |
|---|---|
| Change the login or the default model | Edit `settings.yaml`, `terraform/login.tf` or `terraform/models.tf`, deploy east, test it, then deploy west. No restart is needed. |
| Change the real model behind an address | See [Add or change a model version](models.md#add-or-change-a-model-version), or edit `targets` in `terraform/models.tf` for `chat`, then deploy |
| Add a model | See [Add a model](models.md#add-a-model) |
| Add a provider | Put its key in `.env.gateway` and recreate the gateways. Then add it twice to `terraform/model-providers.tf`, as a provider and under `approved_providers`, and to `ci/check_plan.py`. |
| Add an MCP server | See [Add an MCP server](mcp-servers.md#add-an-mcp-server) |
| Add an agent | See [Add an agent](agents.md#add-an-agent) |
| Replace a provider key | Write a new `.env.gateway` (build step 2), then `docker compose up -d --no-deps --force-recreate east`, test, and repeat for `west` |
| Let another app call | See [Add an app](apps.md#add-an-app) |
| Replace a client secret | In Entra ID. The gateway needs no change. |
| Stop or start one region | `docker compose stop east`, `docker compose start east` |
| Stop everything | `docker compose down`. Konnect keeps the setup. |
| Upgrade the gateways | Change the image version in `compose.yaml`, then `docker compose up -d west`, test, and repeat for `east` |
| Read the logs | `docker compose logs east` |
| Run the containers in Azure | See [Run it in Azure](azure.md) |
| Delete everything in Konnect and rebuild it | See [Rebuilding from nothing](setup.md#rebuilding-from-nothing) |
| Move or rename the project folder | See [Moving or renaming the project folder](setup.md#moving-or-renaming-the-project-folder) |

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `503` with a region, JSON error "high demand" | Gemini is busy. It can affect either region, because both use the same provider. | Try again, or choose `groq` |
| `503` without a region, HTML page "No server is available" | No gateway is ready. After a start they need about 30 seconds. | Wait, then `docker compose ps` and `docker compose logs east` |
| `no configuration file provided` | The command ran outside the project folder | Run it in the folder that holds `compose.yaml` |
| `Choose a region first` | No Terraform workspace is selected | `export TF_WORKSPACE=east`, or `west` |
| `Error asking for state migration action` on GitHub | A `backend "local"` block in `terraform/main.tf`. With a region selected, a fresh checkout then asks a question that nobody can answer. | Leave the block out. The state is found without it. |
| `Backend initialization required` | The backend settings changed since the last `init` | `rm -rf terraform/.terraform`, then `terraform -chdir=terraform init`. This does not touch the state. |
| Terraform plans to add everything again | It cannot find the region's file in `terraform/terraform.tfstate.d/` | Do not apply. Restore the state file first. |
| `404` | The address does not exist, or the `model` field does not belong to it | Use a pair from [Models](models.md) |
| `401` | The token is missing, expired or meant for another API, or its app is not a consumer | Get a new token, and check its file in `apps/` |
| `403` from `/mcp/...` | The tool is not listed in that server's file, or the app is not in its `callers` | Change the file in `mcp/`, then deploy |
| `403` from `/agents/...` | The app is not in `callers` in that agent's file | Add it, then deploy |
| `403` with `error code: 1010`, from Groq or from `/agents/...` | The website protection of the provider or agent, not the gateway. It refuses programs that do not say who they are. | Send a `User-Agent` header with the name of the app |
| `400`, `the sanitizer could not inspect the whole text` | The gateway got no usable answer from the container `ai-pii`. If it happens for every question, it is not running, or still starting. | `docker compose up -d pii`, then `docker compose logs pii`. If it happens now and then, run `python3 tests/test-pii.py --steady`. |
| `PLACEHOLDER0` in an answer | The model changed the placeholder, so the gateway could not put the value back. The company rules ask it not to. | Ask again, or make the rule in `terraform/company-rules.yaml` stricter |
| No logs in Datadog | The key or the site is wrong, or the gateways started before the key was in `.env.gateway` | Check the key as in [Build](setup.md#build), recreate the gateways, then `docker compose logs east \| grep http-log` |
| `400`, `prompt pattern is blocked`, for a question that looks normal | It matches a pattern of the [guardrails](protection.md#guardrails), or an earlier message in the conversation does | Reword it or remove that message. If the pattern is too strict, change it. |
| `429` from `/agents/...` | The limit in the agent's file, or the agent's own limit | Wait, or raise `limit_per_minute` |
| `tests/test-tokens.sh` says that west still answers | The regions do not share the count | Check `docker compose exec redis redis-cli ping`, and that the policy has `custom_id` and a `sync_rate` of 1 |
| `502` or `503` from `/mcp/everything` | The test server is not running, or still starting | `docker compose up -d`, then `docker compose logs mcp-everything` |
| `AADSTS7000215` | Entra ID does not accept the client secret | Create one with `az ad app credential reset --append` |
| `The files or the state changed after this plan was made` | Another change or deployment came in between, or the plan was already applied | Run **Deploy to Konnect** again and review the new plan |
| `Saved plan is stale` | The plan was already applied, or the state changed since | Run `plan` again |
| `Required plugins are not installed` on GitHub | The lock file has no fingerprint of the provider for Linux | See the command below |
| `400`, `401` or `403` with an error from a provider | That provider's key is missing, wrong or restricted. The Groq and NVIDIA values must start with `Bearer `. | Check `.env.gateway`, then recreate the gateways |
| `403` from a model | The app is not in `callers` in that model's file | Add it, then deploy |
| `401`, `Invalid issuer` from NVIDIA | NVIDIA received the caller's Entra ID token instead of its own key | The provider needs its key under `auth.headers`, and the policy `remove-caller-token-everywhere` must be on |
| `410`, "reached its end of life" | The provider has retired the model | Pick another from the provider's model list, test it, and change it under `versions` in the file in `models/`. Callers of the default version change nothing. |
| `429`, `rate limit exceeded` with the provider in the message | The app used up its `tokens_per_minute` | Wait a minute, or raise it in the model's file |
| `429` with another message | The provider's own limit is used up. Groq's free plan allows 10 questions a minute for `openai/gpt-oss-120b`, for all apps together. | Wait, or use a paid tier |
| Answer cut short, `finish_reason: length` | It reached `max_tokens`, which includes thinking | Raise `max_tokens` in the model's file in `models/`, or in `terraform/models.tf` for `chat` |
| Connection refused, `ECONNREFUSED` | The load balancer is not running, or Postman runs in a browser without its desktop agent | `docker compose up -d`, or use the Postman app |

After changing the provider version, record its fingerprints for this Mac and for GitHub, and commit the
lock file:

```bash
terraform -chdir=terraform init -upgrade
terraform -chdir=terraform providers lock -platform=darwin_arm64 -platform=linux_amd64
```
