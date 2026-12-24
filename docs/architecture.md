# Architecture

[Back to the README](../README.md)

![An app gets a token from Entra ID and calls a HAProxy load balancer, which shares requests between two Kong AI Gateway containers, east and west. Each takes its settings from its own Konnect control plane and calls the model the app chose, from Google Gemini, Groq or NVIDIA, an MCP server, Microsoft Learn or DeepWiki, or an A2A agent, Lex.NY or Agent Tools. Each box has the colour of its company. Both gateways check and count the tokens of each app in Redis, hide emails and phone numbers with the help of the container ai-pii, and block questions to a model that contain secrets, card numbers or known attacks. Moving dots show requests going out and answers coming back, and a red dot shows a blocked question that turns back. Inside each gateway a request passes seven steps: check the login, check the limit, hide emails and phone numbers, add the company rules, block secrets and attacks, swap the token for the key of the provider, and call the model, tool or agent. Steps 2 to 5 are only for models. The app, the login, the models, MCP servers and agents light up one after the other. An MCP server gives an AI a tool: it is asked which tools it has, then one is called, and the result comes back. An agent does a whole job: its card is read first, then it gets a task, works on it by itself and returns the result. Groq shows how a model answers: it thinks, then writes word by word while the number of tokens goes up. It only knows PLACEHOLDER0, not the real email. After every request, the gateways send one log entry to Datadog with the region, the status and the tokens, but never the question or the answer. The diagram plays three scenes: a normal day, where one question is answered and one with a secret is blocked; east is down, so the load balancer sends every question to west; and the token limit is used up, which both regions know from Redis, so they refuse with 429.](ai-gateway-overview.svg)

The diagram plays three scenes of about 15 seconds: a normal day, east is down, and the token limit is used up. All values
are examples. The boxes on the right take turns and show what happens inside:

| | Model | MCP server | A2A agent |
|---|---|---|---|
| Purpose | Writes an answer | Gives an AI a tool, for example a search | Does a whole job |
| Inside | Thinks, then answers | Lists its tools, runs the one that is called, returns the result | Shows its card, takes a task, works through the steps by itself, returns the result |
| Who decides the steps | The app | The app, or the AI that uses the tool | The agent |
| What Kong adds, besides the login and the list of apps | Token limit, personal data, company rules, guardrails | Blocks tools that are not listed, limits calls | Limits calls |

Each gateway does the same seven steps, in this order:

| Step | What happens | If it fails | Applies to |
|---|---|---|---|
| 1. Check login | Checks the Entra ID token, and that the app may use what it asks for | `401` or `403` | Everything |
| 2. Check limit | Looks up how many tokens the app used in the last minute, with Redis. See [Token limits](protection.md#token-limits). | `429` | Models. MCP servers and agents have a limit in calls. |
| 3. Hide emails | Replaces emails and phone numbers, with the PII service. See [Personal data](protection.md#personal-data). | `400` | Models |
| 4. Add rules | Puts the company rules in front of the conversation. See [Company rules](protection.md#company-rules). | | Models |
| 5. Block secrets | Refuses keys, card numbers and known attacks. See [Guardrails](protection.md#guardrails). | `400` | Models |
| 6. Swap token | Takes off the caller's token, and adds the provider's own key | | Everything. Only models get a key. |
| 7. Call model | Sends the request on. The answer comes back the same way: the gateway puts personal data back and counts the tokens. | The provider's error | Everything |

A refused request never reaches a provider.

| Component | Role | Production equivalent |
|---|---|---|
| Konnect | Stores the settings and receives usage data. One control plane per region. Not in the request path. | Same |
| `ai-east`, `ai-west` | Authentication, token limits, personal data, company rules, guardrails, model mapping, provider credentials, proxying | One Kubernetes cluster per region |
| `ai-lb` (HAProxy) | Health checks, round robin, failover | Azure Front Door |
| Entra ID | Issues access tokens (OAuth 2.0 client credentials) | Same |
| Gemini, Groq, NVIDIA | Answer the questions. The caller chooses. | Same |
| `ai-redis` (Redis) | Counts the tokens each app uses, for both regions together, see [Token limits](protection.md#token-limits) | Azure Managed Redis |
| `ai-pii` (Kong's PII service) | Finds emails and phone numbers in questions, see [Personal data](protection.md#personal-data) | One deployment in each cluster, with more than one copy |
| Datadog | Receives one log entry for every request, see [Logs in Datadog](logs.md) | Same, with the Datadog agent for metrics of the containers |
| MCP servers | Offer tools to apps. Microsoft Learn and DeepWiki are on the internet. The test server `mcp-everything` runs in Docker and is not in the diagram. | The servers of the app teams |
| Agents | Work on a whole task by themselves. Lex.NY and Agent Tools are public agents on the internet. | The agents of the app teams |

## Entities

Both regions have the same entities, each in its own control plane.

| Entity | Name | Purpose | API gateway counterpart |
|---|---|---|---|
| Model provider | `gemini`, `groq`, `nvidia` | Where the model runs, and the key for it | Service |
| Model | `gemini`, `groq`, `nvidia`, one for each version such as `groq-20b`, and `chat` | The models apps choose from, each with its own address | Route |
| MCP server | `everything`, `microsoft-learn`, `deepwiki` | Tools of app teams, each server with its own address | Route |
| Agent | `ny-law`, `agent-tools` | A2A agents of app teams, each with its own address | Route |
| Policy | `tokens-groq-20b-2000-a-minute` and others | The token limit of each model version | `ai-rate-limiting-advanced` plugin |
| Policy | `guardrail-patterns` | Blocks secrets, card numbers and known attacks in questions to every model | `ai-prompt-guard` plugin |
| Policy | `hide-personal-data` | Hides emails and phone numbers from every model, and puts them back in the answer | `ai-sanitizer` plugin |
| Policy | `company-rules` | Tells every model the company rules | `ai-prompt-decorator` plugin |
| Policy | `log-to-datadog` | Sends one log entry for every request to Datadog, without its content | `http-log` plugin |
| Policy | `limit-10-per-minute` | The limits of the agents, one policy for each number in use | `rate-limiting` plugin |
| Consumer group | `app-kong-api`, `app-reports-app` | One per app. Models and agents allow apps by group. | Consumer group |
| Consumer group | `nobody` | Has no members. Only this group may use unlisted tools, so nobody can. | Consumer group |
| Auth strategy | `entra-id` | Validates Entra ID tokens (OpenID Connect) | `openid-connect` plugin |
| Consumer | `kong-api`, `reports-app` | An Entra app that may call. `custom_id` is its client ID | Consumer |
| Policy | `remove-caller-token-everywhere` | Takes the caller's token off every request before it leaves the gateway. The MCP servers name `remove-caller-token`, which does the same. | `request-transformer` plugin |
| Vault | `environment` | Lets the gateways read secrets from their own `AI_` variables | None |
| Data plane certificate | `local-data-plane` | Lets the gateway connect to Konnect | Same |

## Request lifecycle

The [diagram](#architecture) shows what each gateway does, as seven icons.

1. The app gets an access token from Entra ID with its client ID and secret.
2. It sends a `POST` request in the OpenAI format to the address of the model it wants, with the token.
3. HAProxy picks a healthy region.
4. The gateway checks the token's signature, issuer, expiry and audience, then matches its `azp` claim to
   a consumer. If anything fails, the call is refused and nothing reaches a provider.
5. It removes the token, finds the real model behind the address, and adds that provider's key
   from its own environment.
6. It converts the provider's answer to the OpenAI format, including the token counts in `usage`.
7. HAProxy adds `X-Region` to show which region answered.

For a model, it also does this before the question leaves, in this order: it checks the [token limit](protection.md#token-limits) of
the app, hides [personal data](protection.md#personal-data), adds the [company rules](protection.md#company-rules), and applies the
[guardrails](protection.md#guardrails). After step 6 it puts the
personal data back and counts the tokens.

For an MCP server, steps 1 to 4 are the same. The gateway then removes the token, checks that the app may use the
tool, counts the call against the limit, and passes it to the server. A blocked tool gets `403` and never reaches it.
For an agent, it checks that the app may use the agent, instead of a tool.

## Files

| Path | Purpose |
|---|---|
| `apps/`, `models/`, `mcp/`, `a2a/` | One file per app, model, MCP server and agent. `_template.yaml` is the form for app teams. |
| `settings.yaml` | The Entra ID tenant and app. Terraform, the plan checks and the tests read it. |
| `terraform/main.tf` | The gateway, its certificate and the Terraform provider |
| `terraform/login.tf` | How callers log in, and that their token never leaves the gateway |
| `terraform/model-providers.tf` | Google, Groq and NVIDIA, with references to their keys, and which data they may get |
| `terraform/apps.tf`, `models.tf`, `mcp.tf`, `a2a.tf` | Turn the files of the folder with the same name into settings, and hold the rules for them |
| `terraform/guardrails.yaml`, `guardrails.tf` | What no app may send to a model |
| `terraform/personal-data.tf` | Which personal data is hidden from every model |
| `terraform/company-rules.yaml`, `company-rules.tf` | What every model is told before each question |
| `terraform/datadog.tf` | What is sent to Datadog, and what is left out |
| `terraform/outputs.tf` | The Konnect addresses for the containers |
| `terraform/terraform.tfstate.d/` | Terraform's record of what it created, one file per region. No secrets. |
| `compose.yaml`, `haproxy.cfg` | The containers and the load balancer |
| `aks.sh` | Runs the same containers in Azure |
| `tests/` | One script per promise of this gateway. `tests/test-all.sh` runs them all. |
| `ci/check_plan.py` | The rules a plan must meet before it can be approved |
| `ci/guardrail_examples.py` | Invented examples that the guardrail must block or let through |
| `ci/deploy.sh`, `approval.sh`, `check_secrets.py` | The steps behind the workflows in `.github/workflows/` |
| `.mcp.json`, `.codex/config.toml` | The MCP servers for VS Code, Claude Code and Codex. No secrets. |

These are not in Git:

| Path | Purpose |
|---|---|
| `.env.gateway` | **Secret.** The keys for Gemini, Groq, NVIDIA and Datadog |
| `certs/data-plane.key` | **Secret.** The private key. The certificate next to it is public, and in Git. |
| `endpoints.east.env`, `endpoints.west.env` | Konnect addresses, written by Terraform |

## Credentials

The Terraform provider does not treat API keys as secrets, so it would write them to the state as plain
text. The state is in Git, so no key may pass through Terraform.

| Credential | Used by | Stored in | In the Terraform state |
|---|---|---|---|
| Gemini key | The gateways, to call Google | `.env.gateway` | Only a reference: `{vault://environment/gemini-api-key}` |
| Groq key | The gateways, to call Groq | `.env.gateway`, as `Bearer <key>` | Only a reference: `{vault://environment/groq-auth}` |
| NVIDIA key | The gateways, to call NVIDIA | `.env.gateway`, as `Bearer <key>` | Only a reference: `{vault://environment/nvidia-auth}` |
| Datadog API key | The gateways, to send logs | `.env.gateway` | Only a reference: `{vault://environment/datadog-api-key}` |
| Client secret | Apps, to get a token | Entra ID and the app. The gateway never sees it. | No |
| Data plane private key | Both gateways, to connect to Konnect | `certs/data-plane.key` | No, only the public certificate |
| Konnect token | Terraform | The GitHub secret `KONNECT_TOKEN`, or your terminal session | No |
