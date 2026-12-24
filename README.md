# Kong AI Gateway: models, MCP servers and agents, active-active

Reference implementation of Kong AI Gateway 2.x. Konnect hosts the control planes, one per
region. Two self-managed gateways, east and west, run in Docker behind an HAProxy load balancer. Apps send a
token from Microsoft Entra ID, and choose a model and version by its address, such as `/groq/v1` or `/groq-20b/v1`.
The gateway finds the real model behind it, and holds the providers' keys. The MCP servers and
agents of app teams are published through the same gateways, at `/mcp/<name>` and `/agents/<name>`.

For every model, the gateways also limit the tokens each app may use, with one count for both regions, hide
emails and phone numbers, add the company rules, and block questions that contain secrets, card numbers or known attacks.

App teams ask for a model, an MCP server or an agent with one YAML file. Nobody needs to write Terraform for that.

Terraform manages everything in Konnect, through GitHub Actions. Docker Compose runs the gateways.

**Scope:** local proof of concept on macOS. It demonstrates behaviour, not production availability:
everything shares one laptop. It is separate from the API gateway project, but shares its Entra ID app.

**Contents:**
[1 Architecture](#1-architecture) ·
[2 Request lifecycle](#2-request-lifecycle) ·
[3 Files](#3-files) ·
[4 Build](#4-build) ·
[5 Verification](#5-verification) ·
[6 Operations](#6-operations) ·
[7 Troubleshooting](#7-troubleshooting) ·
[8 Decisions and gaps](#8-design-decisions-and-known-gaps)

**How do I:**
[add a model](#add-a-model) ·
[add or change a version](#add-or-change-a-model-version) ·
[add an MCP server](#add-an-mcp-server) ·
[add an agent](#add-an-agent) ·
[let another app in](#let-another-app-in) ·
[change a guardrail](#guardrails) ·
[hide personal data](#personal-data) ·
[change the company rules](#company-rules) ·
[see who uses what](#logs-in-datadog) ·
[deploy](#applying-changes) ·
[test MCP](#test-an-mcp-server) ·
[test an agent](#test-an-agent) ·
[use MCP in VS Code, Claude Code and Codex](#use-the-mcp-servers-in-vs-code-claude-code-and-codex)

---

## 1. Architecture

![An app gets a token from Entra ID and calls a HAProxy load balancer, which shares requests between two Kong AI Gateway containers, east and west. Each takes its settings from its own Konnect control plane and calls the model the app chose, from Google Gemini, Groq or NVIDIA, an MCP server, Microsoft Learn or DeepWiki, or an A2A agent, Lex.NY or Agent Tools. Each box has the colour of its company. Both gateways check and count the tokens of each app in Redis, hide emails and phone numbers with the help of the container ai-pii, and block questions to a model that contain secrets, card numbers or known attacks. Moving dots show requests going out and answers coming back, and a red dot shows a blocked question that turns back. Inside each gateway a request passes seven steps: check the login, check the limit, hide emails and phone numbers, add the company rules, block secrets and attacks, swap the token for the key of the provider, and call the model, tool or agent. Steps 2 to 5 are only for models. The app, the login, the models, MCP servers and agents light up one after the other. An MCP server gives an AI a tool: it is asked which tools it has, then one is called, and the result comes back. An agent does a whole job: its card is read first, then it gets a task, works on it by itself and returns the result. Groq shows how a model answers: it thinks, then writes word by word while the number of tokens goes up. It only knows PLACEHOLDER0, not the real email. After every request, the gateways send one log entry to Datadog with the region, the status and the tokens, but never the question or the answer. The diagram plays three scenes: a normal day, where one question is answered and one with a secret is blocked; east is down, so the load balancer sends every question to west; and the token limit is used up, which both regions know from Redis, so they refuse with 429.](docs/ai-gateway-overview.svg)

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
| 2. Check limit | Looks up how many tokens the app used in the last minute, with Redis. See [Token limits](#token-limits). | `429` | Models. MCP servers and agents have a limit in calls. |
| 3. Hide emails | Replaces emails and phone numbers, with the PII service. See [Personal data](#personal-data). | `400` | Models |
| 4. Add rules | Puts the company rules in front of the conversation. See [Company rules](#company-rules). | | Models |
| 5. Block secrets | Refuses keys, card numbers and known attacks. See [Guardrails](#guardrails). | `400` | Models |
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
| `ai-redis` (Redis) | Counts the tokens each app uses, for both regions together, see [Token limits](#token-limits) | Azure Cache for Redis, with a copy in the other region |
| `ai-pii` (Kong's PII service) | Finds emails and phone numbers in questions, see [Personal data](#personal-data) | One deployment in each cluster, with more than one copy |
| Datadog | Receives one log entry for every request, see [Logs in Datadog](#logs-in-datadog) | Same, with the Datadog agent for metrics of the containers |
| MCP servers | Offer tools to apps. Microsoft Learn and DeepWiki are on the internet. The test server `mcp-everything` runs in Docker and is not in the diagram. | The servers of the app teams |
| Agents | Work on a whole task by themselves. Lex.NY and Agent Tools are public agents on the internet. | The agents of the app teams |

### Entities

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

### Models

Each file in `models/` holds one model with all its versions, for the apps named in it. The caller chooses the model
and, if it matters, the version: `/<file name>/v1` for the default version, or `/<file name>-<version>/v1` for a fixed one.

| Address | `"model"` in the request | Real model | Provider |
|---|---|---|---|
| `/gemini/v1/chat/completions` | `gemini` | The default version, `v4` | Google Gemini |
| `/gemini-v4/v1/chat/completions` | `gemini-v4` | `gemini-4-hydrogen` | Google Gemini |
| `/groq/v1/chat/completions` | `groq` | The default version, `120b` | Groq, through its OpenAI-compatible API |
| `/groq-120b/v1/chat/completions` | `groq-120b` | `openai/gpt-oss-120b` | Groq |
| `/groq-20b/v1/chat/completions` | `groq-20b` | `openai/gpt-oss-20b` | Groq |
| `/nvidia/v1/chat/completions` | `nvidia` | The default version, `v3-5` | NVIDIA, through its OpenAI-compatible API |
| `/nvidia-v3-5/v1/chat/completions` | `nvidia-v3-5` | `nvidia/nemotron-3.5-lightning-30b-a3b` | NVIDIA |
| `/v1/chat/completions` | `chat` | `gemini-4-hydrogen` | Google Gemini. The default, for every registered app. Set in `terraform/main.tf`. |

The address and the `model` field must belong together: `groq` at `/gemini/v1` is refused. Apps never see the
real model, so the default version can change without changing any app.

### Token limits

Each version has its own limit, `tokens_per_minute` in the model's file. It counts questions and answers, for each app
separately. When it is used up, the app gets `429` until the minute has passed.

| Version | Tokens a minute for each app |
|---|---|
| `gemini-v4` | 10,000 |
| `groq-120b` | 5,000 |
| `groq-20b` | 2,000 |
| `nvidia-v3-5` | 10,000 |
| `chat` | 10,000, set in `terraform/models.tf` |

- The default address counts with its version: `groq` and `groq-120b` share one count.
- If Redis is down, each gateway counts on its own until it is back.

East and west share the count, because the load balancer sends an app to both. They exchange it through Redis every
second, so what an app uses in one region reaches the other about a second later.

How a request is counted, for example `kong-api` asking `groq-20b`:

1. The gateway checks the token and finds the app.
2. It looks up how many tokens the app has used on this version in the last minute, in both regions.
3. At 2,000 or more, the app gets `429` and the provider is never called.
4. Below that, the question goes to Groq, and the answer comes back with the number of tokens it used.
5. The gateway adds that number to the count, and the other region has it about a second later.

The count changes after the answer, so the last answer can go over the limit, by at most `max_tokens` and the length
of the question for each request that runs at that moment. It is a soft limit.

`terraform/models.tf` makes one policy for each version from the files in `models/`:

| Setting | Value | Why |
|---|---|---|
| `limit`, `window_size` | `tokens_per_minute`, 60 seconds | From the model's file |
| `tokens_count_strategy` | `total_tokens` | Questions and answers both cost money |
| `match` | `consumer`, by `custom_id` | Each app has its own count. Its Entra client ID is the same in both regions, its internal ID is not. |
| `strategy`, `sync_rate` | `redis`, `1` | The regions exchange their counts every second. With `0`, a region writes at once, but only learns what the other one used after an answer of its own. |
| `namespace` | `tokens-a-minute-groq-20b` | One count for a version, whichever address the app uses |

Redis holds one entry for each version and minute, such as `1798069860:60:tokens-a-minute-groq-20b`: when the minute started,
its length in seconds, and the version. To see the entries of the last minutes:

```bash
docker compose exec -T redis redis-cli --scan
```

### Guardrails

Before a question goes to a provider, the gateway compares it with the patterns in `terraform/guardrails.yaml`. If one
matches, the app gets `400` and the question never leaves the gateway. This covers every model, new ones included, and
app teams cannot switch it off.

| Group | Blocks |
|---|---|
| `secrets` | Private keys, access tokens, and keys of OpenAI, Anthropic, Groq, NVIDIA, Google, AWS, GitHub, Slack, Konnect and Entra ID |
| `personal-numbers` | Card numbers, and US social security numbers written with dashes |
| `attacks` | The best-known phrases, such as "ignore all previous instructions" |

- **What it reads:** what users write and what tools return, in the whole conversation. After a block, the app must take
  that message out of the conversation, or every later question is blocked too.
- **What it does not read:** the app's own instructions (the `system` message), and the answers of the model.
- **MCP servers and agents** are left out, because their requests are not chat messages.
- **Known limits:** patterns find only what they describe. A reworded attack gets through, and a harmless text that
  quotes one is blocked, and so is another 16-digit number that looks like a card.

How a question is checked, for example a user pasting an API key into a question for `groq`:

1. The gateway checks the token, the access to `groq` and the token limit.
2. It compares the question with the patterns. `groq-key` matches.
3. The app gets `400` with `prompt pattern is blocked`, without the pattern itself. Groq is never called, and no tokens are counted.

`terraform/guardrails.tf` makes one policy from the patterns:

| Setting | Value | Why |
|---|---|---|
| `global` | `true` | Covers every model without naming it |
| `condition` | Not `/mcp/` or `/agents/` | Their requests are not chat messages |
| `deny_patterns` | All patterns of `guardrails.yaml`, joined into 10 or fewer | One match is enough to block. Kong takes at most 10, of 500 characters each. |
| `message_selection` | `user`, `tool_result` | The parts that come from outside the app |
| `rejection_mode` | `none` | `400`, without telling an attacker what matched |

To change a pattern, edit `terraform/guardrails.yaml` and add an example to `ci/guardrail_examples.py`. The pipeline tries
all examples on the patterns before it asks for approval. A changed pattern replaces the policy, so it needs `deletes`
in the comment, and there is no guardrail for a moment while it is replaced.

### Personal data

Emails and phone numbers never reach a provider. The gateway replaces them before the question leaves, and puts the real
values back in the answer. This covers every model, and app teams cannot switch it off.

```
App sends:   Write to anna@example.com or call 212-555-0187
Model gets:  Write to PLACEHOLDER0 or call PLACEHOLDER1
App gets:    the answer, with the real email and number
```

The container `ai-pii` finds the values. The gateways send it the text inside Docker, so it is checked on this machine.

| Setting in `terraform/personal-data.tf` | Value | Why |
|---|---|---|
| `anonymize` | `email`, `phone` | Both have a clear format. `general` adds names, but always with places and organizations, which spoils questions about them. |
| `recover_redacted` | `true` | The app gets a usable answer |
| `stop_on_error` | `true` | Without the container, the models refuse questions instead of sending them as they are |
| `skip_logging_sanitized_items` | `true` | The hidden values are not written to a log |
| `message_selection` | The whole conversation | Earlier answers hold the real values again |
| `chunking` | On | Long texts are checked in parts |

What app teams should know:

- **No streaming.** The gateway needs the whole answer to put the values back, so it arrives at once.
- **Names, addresses and places are not hidden.** Neither are emails at internal domains, such as `anna@corp.internal`.
- **Other numbers can be hidden too.** A 10-digit order number looks like a phone number. The model cannot calculate with
  it or compare it, but the answer shows it correctly.
- **When the container is down**, every question to a model gets `400` with `the sanitizer could not inspect the whole
  text`. MCP servers and agents keep working, and the models are back as soon as the container is.
- **English only.** Other languages have their own image, see `compose.yaml`.
- **MCP servers and agents** are left out.

Start the container before the policy is deployed, or every question fails until it runs. A changed setting replaces the
policy, so it needs `deletes` in the comment, and for a moment nothing is hidden.

### Company rules

Every model gets the same short instructions before each question, from `terraform/company-rules.yaml`. App teams don't have
to write them, and a new model has them from the first question.

```
App sends:   What is the capital of France?
Model gets:  Company rules: - Answer in the language of the question. - If you are not sure, say so. ...
             What is the capital of France?
```

| Rule | Why |
|---|---|
| Answer in the language of the question | Users write in different languages |
| Say so when not sure, and never invent facts or sources | A wrong answer that sounds sure is worse than none |
| Copy words such as `PLACEHOLDER0` exactly | The gateway can only put [personal data](#personal-data) back if the placeholder is unchanged |
| Suggest an expert for legal, medical or money decisions | The model does not decide for people |

- **The app's own instructions still count.** The company rules come first, then the app's `system` message.
- **Rules are requests, not walls.** A model usually follows them, but nothing forces it. What must never happen belongs
  in the [guardrails](#guardrails).
- **Every rule costs tokens on every question**, and they count against the token limit of the app. So all rules together
  may have 500 characters.
- **MCP servers and agents** are left out.

To change a rule, edit the file and deploy. A changed rule replaces the policy, so it needs `deletes` in the comment, and
for a moment the models get no rules. The rule about placeholders must stay, and the pipeline checks that.

### Logs in Datadog

Both gateways send one log entry for every request to Datadog, for models, MCP servers and agents. Kong sends it directly
with an API key, so there is no Datadog agent to run. It happens after the answer, so it does not slow the app down, and
if Datadog cannot be reached, requests are answered as usual.

| In the log | Field in Datadog | Answers |
|---|---|---|
| App | `@consumer.username` | Who uses it? |
| Model, MCP server or agent | `@route.name` | What do they use? |
| Status | `@response.status` | `200`, refused by a limit (`429`) or by a guardrail (`400`)? |
| Tokens | `@ai.proxy.usage.total_tokens` | How much? |
| Cost | `@ai.proxy.usage.cost` | How much money? |
| Time in milliseconds | `@latencies.request` | How fast? |
| Region | tag `region:east` or `region:west` | Where? |

**Never in the log:** questions and answers, headers (with tokens and cookies), IP addresses, and what stands behind the
`?` of an address. `terraform/datadog.tf` takes them out before sending, and the pipeline refuses a change that lets them in.

To use another Datadog site, change `datadog_site` in `terraform/datadog.tf`. In Datadog, search the logs for
`source:kong service:ai-gateway`.

### MCP servers

Each file in `mcp/` publishes one server at `/mcp/<file name>`. The app team runs the server, and the gateway
passes requests on to it.

| Address | Server | Tools allowed |
|---|---|---|
| `/mcp/everything` | The official MCP test server, in the container `mcp-everything` | `echo` |
| `/mcp/microsoft-learn` | Microsoft Learn, on the internet | `microsoft_docs_search`, `microsoft_docs_fetch` |
| `/mcp/deepwiki` | DeepWiki, documentation for public GitHub projects, on the internet | `read_wiki_structure`, `read_wiki_contents` |

The gateway requires an Entra ID token, allows only the listed tools and callers, limits tool calls, and logs
who used which tool, but not what they sent. It removes the caller's token before passing a request on.

### Agents

Each file in `a2a/` publishes one A2A agent at `/agents/<file name>`. A model answers and an MCP server offers
tools, but an agent takes a whole task and decides by itself how to do it. The app team runs the agent.

| Address | Agent | What it does |
|---|---|---|
| `/agents/ny-law` | Lex.NY, a public agent for legal research | Answers questions about New York law with links to its sources, and checks citations. Not legal advice. |
| `/agents/agent-tools` | Agent Tools Research, a public AI analyst | Answers questions about AI tools, at most 20 an hour |

The gateway requires an Entra ID token, allows only the listed apps, limits calls and removes the caller's token. An
app can use the whole agent or nothing: the gateway cannot allow single skills, or see what the agent does itself.

## 2. Request lifecycle

The [diagram](#1-architecture) shows what each gateway does, as seven icons.

1. The app gets an access token from Entra ID with its client ID and secret.
2. It sends a `POST` request in the OpenAI format to the address of the model it wants, with the token.
3. HAProxy picks a healthy region.
4. The gateway checks the token's signature, issuer, expiry and audience, then matches its `azp` claim to
   a consumer. If anything fails, the call is refused and nothing reaches a provider.
5. It removes the token, finds the real model behind the address, and adds that provider's key
   from its own environment.
6. It converts the provider's answer to the OpenAI format, including the token counts in `usage`.
7. HAProxy adds `X-Region` to show which region answered.

For a model, it also does this before the question leaves, in this order: it checks the [token limit](#token-limits) of
the app, hides [personal data](#personal-data), adds the [company rules](#company-rules), and applies the
[guardrails](#guardrails). After step 6 it puts the
personal data back and counts the tokens.

For an MCP server, steps 1 to 4 are the same. The gateway then removes the token, checks that the app may use the
tool, counts the call against the limit, and passes it to the server. A blocked tool gets `403` and never reaches it.
For an agent, it checks that the app may use the agent, instead of a tool.

## 3. Files

| Path | Purpose | In Git |
|---|---|---|
| `terraform/main.tf` | The gateway, providers and their key references, login, apps and the default model | Yes |
| `terraform/models.tf` | Turns the files in `models/` into models, lists the approved providers, and holds the rules | Yes |
| `models/` | One file per model. `_template.yaml` is the form for app teams. | Yes |
| `terraform/guardrails.yaml` | What no app may send to a model | Yes |
| `terraform/guardrails.tf` | Turns those patterns into one policy for the whole gateway | Yes |
| `terraform/personal-data.tf` | Which personal data is hidden from every model | Yes |
| `terraform/datadog.tf` | What is sent to Datadog, and what is left out | Yes |
| `terraform/company-rules.yaml` | What every model is told before each question | Yes |
| `terraform/company-rules.tf` | Turns those rules into one policy for the whole gateway | Yes |
| `terraform/mcp.tf` | Turns the files in `mcp/` into MCP servers, and holds the rules for them | Yes |
| `mcp/` | One file per MCP server. `_template.yaml` is the form for app teams. | Yes |
| `terraform/a2a.tf` | Turns the files in `a2a/` into agents with their limits, and holds the rules for them | Yes |
| `a2a/` | One file per agent. `_template.yaml` is the form for app teams. | Yes |
| `test-tokens.sh` | Uses up a token limit in east, and checks that west refuses it too | Yes |
| `test-guardrails.py` | Sends invented secrets and attacks, and checks that they are blocked | Yes |
| `test-pii.py` | Checks that a model never sees emails and phone numbers, and that the app gets them back | Yes |
| `test-rules.py` | Checks that every model gets the company rules, and that an app's own instructions still count | Yes |
| `test-token-removal.sh` | Checks that a server never sees the caller's token | Yes |
| `test-access.sh` | Checks that an app without access is kept out | Yes |
| `test-agent.py` | Shows the card of an agent and sends it a task through the gateway | Yes |
| `.mcp.json`, `.codex/config.toml` | The MCP servers for VS Code, Claude Code and Codex. No secrets. | Yes |
| `test-mcp.py` | Lists and uses the tools of an MCP server through the gateway | Yes |
| `terraform/terraform.tfstate.d/` | Terraform's record of what it created, one file per region. No secrets. | Yes |
| `compose.yaml` | East, west, the load balancer, Redis, the PII service and the MCP test server | Yes |
| `haproxy.cfg` | Load balancing and health checks | Yes |
| `test-all.sh` | Runs every test, and shows one line for each | Yes |
| `test.sh` | Gets a token and asks a test question | Yes |
| `.github/workflows/checks.yml` | Validates every pull request and shows its plan | Yes |
| `.github/workflows/deploy.yml` | Makes a plan and opens an issue that asks for approval | Yes |
| `.github/workflows/approve.yml` | Applies the plan when someone approves it in the issue | Yes |
| `ci/check_plan.py` | The rules a plan must meet before it can be approved | Yes |
| `ci/guardrail_examples.py` | Invented examples that the guardrail must block or let through | Yes |
| `ci/deploy.sh`, `ci/approval.sh`, `ci/check_secrets.py` | The steps behind the workflows | Yes |
| `docs/ai-gateway-overview.svg` | The diagram in [Architecture](#1-architecture) | Yes |
| `endpoints.east.env`, `endpoints.west.env` | Konnect addresses, written by Terraform | No |
| `.env.gateway` | **Secret.** The keys for Gemini, Groq, NVIDIA and Datadog | No |
| `certs/data-plane.crt` | Public certificate. Terraform uploads it. | Yes |
| `certs/data-plane.key` | **Secret.** The private key | No |

### Credentials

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

## 4. Build

This creates everything from nothing. If the gateways already exist in Konnect, see
[Working from a fresh copy](#working-from-a-fresh-copy) instead.

**Prerequisites:** Docker Desktop, Terraform 1.7 or later, a Konnect account and token, and API keys
for Gemini, Groq and NVIDIA.

```bash
# 1. Certificate for the connection to Konnect
mkdir -p certs
openssl req -new -x509 -nodes -newkey rsa:2048 -days 365 -subj "/CN=ai-gateway" \
  -keyout certs/data-plane.key -out certs/data-plane.crt
chmod 640 certs/data-plane.key

# 2. Provider keys, for the gateways only
read -s "KEY?Gemini key: "; echo
(umask 077; printf 'AI_GEMINI_API_KEY=%s\n' "$KEY" > .env.gateway)
read -s "KEY?Groq key: "; echo
printf 'AI_GROQ_AUTH=Bearer %s\n' "$KEY" >> .env.gateway
read -s "KEY?NVIDIA key: "; echo
printf 'AI_NVIDIA_AUTH=Bearer %s\n' "$KEY" >> .env.gateway
read -s "KEY?Datadog API key: "; echo
printf 'AI_DATADOG_API_KEY=%s\n' "$KEY" >> .env.gateway
curl -s https://api.datadoghq.com/api/v1/validate -H @<(printf 'DD-API-KEY: %s' "$KEY"); unset KEY; echo

# 3. Konnect
read -s "KONNECT_TOKEN?Konnect token: "; export KONNECT_TOKEN; echo
terraform -chdir=terraform init
for region in east west; do
  terraform -chdir=terraform workspace new $region
  terraform -chdir=terraform plan -out=$region.tfplan
  terraform -chdir=terraform apply $region.tfplan
  terraform -chdir=terraform output -raw endpoints > endpoints.$region.env
done

# 4. Gateways
docker compose up -d
```

## 5. Verification

**Everything at once**, in about 5 minutes, after a deployment or a change of the containers:

```bash
bash test-all.sh          # or: bash test-all.sh west
```

It asks once for the secret of `kong-api`, runs all tests below that need no change to the containers, and shows one line
for each. Tests 3, 4 and 18, which stop a container, and test 19 are not in it.

**One by one:**

```bash
docker compose ps
read -s "CLIENT_SECRET?kong-api secret: "; export CLIENT_SECRET; echo
bash test.sh "Say hello"
bash test.sh "Say hello"
```

| # | Test | Expected |
|---|---|---|
| 1 | `docker compose ps` | `ai-east`, `ai-west`, `ai-lb`, `ai-redis`, `ai-pii` and `mcp-everything` running |
| 2 | `test.sh` twice | `200`, from a different region each time |
| 3 | `docker compose stop east`, then `test.sh` | `200` from west |
| 4 | `docker compose start east`, wait 20 seconds, then `test.sh` twice | East answers again |
| 5 | The request below, without a token | `401` |
| 6 | `bash test-access.sh`, then `bash test-access.sh west` | `PASS` on every line: an app that no file names gets only `chat` |
| 7 | `bash test.sh "Say hello" gemini`, then `groq` and `nvidia` | `200`, with the real model in the `model` field of the answer |
| 8 | `bash test.sh "Say hello" groq east`, then `groq west` | `200` from that region, without the load balancer |
| 9 | `bash test.sh "Say hello" groq-20b` | `200`, with `openai/gpt-oss-20b` in the `model` field |
| 10 | `python3 test-mcp.py everything` | Only `echo` is listed |
| 11 | `python3 test-mcp.py everything echo message=hello` | `Echo: hello` |
| 12 | `python3 test-mcp.py everything get-sum a=2 b=3` | `403`: the server has this tool, but it is not allowed |
| 13 | `python3 test-agent.py ny-law "What is the statute of limitations for breach of contract in New York?"` | An answer with sources, and `State: completed` |
| 14 | `bash test-tokens.sh` | `PASS` on every line: after using up `groq-20b` in east, west refuses it too |
| 15 | `bash test-token-removal.sh` | `PASS`: no request reached the MCP test server with a token |
| 16 | `python3 test-guardrails.py` | `PASS` on every line, for both regions |
| 17 | `python3 test-pii.py` | `PASS` on every line, for both regions. It asks 14 questions, and waits when the provider's free plan allows fewer in a minute. |
| 18 | `docker compose stop pii`, then `python3 test-pii.py --down`, then `docker compose start pii` | `PASS`: questions are refused while the container is down |
| 19 | `python3 test-pii.py --steady` | `PASS` on every line: the container answers every question, one by one, 20 at once, and after a pause. Uses no tokens. |
| 20 | `python3 test-rules.py` | `PASS` on every line, for both regions |
| 21 | **Checks** on a pull request without changes to `terraform/`, `models/`, `mcp/` or `a2a/` | No changes, for both regions |

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:8000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model": "chat", "messages": [{"role": "user", "content": "Hello"}]}'
```

### Call it with curl

Set `CLIENT_SECRET` as above. The first command gets a token, which lasts about an hour.

```bash
TOKEN=$(curl -s https://login.microsoftonline.com/d2b71c13-af02-4110-8fba-7459cec3dd52/oauth2/v2.0/token \
  -d grant_type=client_credentials \
  -d client_id=f23750c7-ecd1-4ab7-b9cd-18b340dd67eb \
  -d scope=api://f23750c7-ecd1-4ab7-b9cd-18b340dd67eb/.default \
  --data-urlencode "client_secret=$CLIENT_SECRET" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')

curl -i http://localhost:8000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer $TOKEN" \
  -d '{"model": "chat", "messages": [{"role": "user", "content": "Say hello"}]}'
```

### Call it with Postman

Create an environment with a `client_secret` variable, marked as sensitive, then import these one at a
time with **Import**.

```bash
curl --location 'https://login.microsoftonline.com/d2b71c13-af02-4110-8fba-7459cec3dd52/oauth2/v2.0/token' \
  --data-urlencode 'grant_type=client_credentials' \
  --data-urlencode 'client_id=f23750c7-ecd1-4ab7-b9cd-18b340dd67eb' \
  --data-urlencode 'client_secret={{client_secret}}' \
  --data-urlencode 'scope=api://f23750c7-ecd1-4ab7-b9cd-18b340dd67eb/.default'
```

```bash
curl --location 'http://localhost:8000/v1/chat/completions' \
  --header 'Content-Type: application/json' \
  --header 'Authorization: Bearer {{access_token}}' \
  --data '{"model": "chat", "messages": [{"role": "user", "content": "Say hello"}]}'
```

In the first request, add this under **Scripts > Post-response**. It saves the token for the second one:

```javascript
pm.environment.set("access_token", pm.response.json().access_token);
```

Do not export the environment into this folder, because it can contain the secret.

### Test an MCP server

`test-mcp.py` gets a token, starts an MCP session and lists or uses tools, as an AI app would. It asks for the
client secret if `CLIENT_SECRET` is not set.

```bash
python3 test-mcp.py deepwiki
python3 test-mcp.py deepwiki read_wiki_structure repoName=Kong/kong
python3 test-mcp.py deepwiki ask_wiki_question repoName=Kong/kong question="What is Kong?"
```

| Command | Expected |
|---|---|
| Only the server name | The allowed tools, and no others |
| An allowed tool | Its answer |
| A tool that is not in the server's file | `403` |

Add `east` or `west` at the end to test one region. To see that a token is required:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://localhost:8000/mcp/deepwiki \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}'
```

This must print `401`.

### Test an agent

`test-agent.py` reads the agent's card to find out which A2A version it speaks, and sends it a task. It waits up to
a minute for a longer task.

```bash
python3 test-agent.py ny-law
python3 test-agent.py ny-law "What is the statute of limitations for breach of contract in New York?"
python3 test-agent.py agent-tools "What share of MCP servers actually work?"
```

| Command | Expected |
|---|---|
| Only the agent's name | Its card, with the skills it offers |
| A name and a task | Its answer, and `State: completed` |

Add `east` or `west` at the end to test one region. The card should show the address of the gateway. If it shows the
agent's own address, apps that follow the card would go around the gateway, so give them the address `/agents/<name>`.

### Use the MCP servers in VS Code, Claude Code and Codex

The settings are in this folder and hold no secrets. Each tool reads the token from the variable `KONG_TOKEN`.

| Tool | Settings |
|---|---|
| Claude Code, VS Code | `.mcp.json` |
| Codex | `.codex/config.toml` |

First get a token. The secret is asked for and not stored:

```bash
unset CLIENT_SECRET
export KONG_TOKEN=$(python3 test-mcp.py --token)
```

Then start the tool **from the same terminal**, so that it sees the token.

**VS Code** needs GitHub Copilot. Quit VS Code completely first, then:

```bash
code .
```

1. Trust the folder, then run **MCP: List Servers** from the Command Palette and start `kong-deepwiki`.
2. Open the chat in agent mode and ask: *Use kong-deepwiki to list the documentation topics of Kong/kong.*

**Claude Code**

```bash
claude
```

1. Accept the project's MCP servers when asked, then run `/mcp`. The three servers should be connected.
2. Ask the same question.

**Codex**

```bash
codex
```

1. Trust the folder when asked, then run `/mcp` to see the servers.
2. Ask the same question.

To use a server in every project, add it to the tool's user settings instead:

```bash
claude mcp add --transport http --scope user kong-deepwiki http://localhost:8000/mcp/deepwiki --header 'Authorization: Bearer ${KONG_TOKEN}'
codex mcp add kong-deepwiki --url http://localhost:8000/mcp/deepwiki --bearer-token-env-var KONG_TOKEN
```

| Symptom | Fix |
|---|---|
| `401`, or the tool asks to sign in | The token lasts about an hour. Quit the tool, get a new token, and start it again from that terminal. |
| `403` | The tool is not in the server's file in `mcp/` |
| `429` | More calls than `limit_per_minute` |
| No servers in the list | The tool was not started in this folder, or the folder is not trusted |

After onboarding a server, add it to `.mcp.json` and `.codex/config.toml` too.

These tools act on what a server returns, so read a tool call before approving it. Everyone who uses this setup
appears in the logs as the app `kong-api`, not under their own name. See
[Planned: sign-in per person](#planned-sign-in-per-person).

### Call it from code

Any OpenAI-compatible client works with a model's base URL, such as `http://localhost:8000/groq/v1`, its name, `groq`, and an
access token as its API key. Such clients send the key as `Authorization: Bearer`.

## 6. Operations

| Task | How |
|---|---|
| Change the login, apps or default model | Edit `terraform/main.tf`, deploy east, test it, then deploy west. No restart is needed. |
| Change the real model behind an address | See [Add or change a model version](#add-or-change-a-model-version), or edit `targets` in `terraform/main.tf` for `chat`, then deploy |
| Add a model | See [Add a model](#add-a-model) |
| Add a provider | Put its key in `.env.gateway` and recreate the gateways. Then add it to `terraform/main.tf`, to `approved_providers` in `terraform/models.tf`, and to `ci/check_plan.py`. |
| Add an MCP server | See [Add an MCP server](#add-an-mcp-server) |
| Add an agent | See [Add an agent](#add-an-agent) |
| Replace a provider key | Write a new `.env.gateway` (build step 2), then `docker compose up -d --no-deps --force-recreate east`, test, and repeat for `west` |
| Let another app call | See [Let another app in](#let-another-app-in) |
| Replace a client secret | In Entra ID. The gateway needs no change. |
| Stop or start one region | `docker compose stop east`, `docker compose start east` |
| Stop everything | `docker compose down`. Konnect keeps the setup. |
| Upgrade the gateways | Change the image version in `compose.yaml`, then `docker compose up -d west`, test, and repeat for `east` |
| Read the logs | `docker compose logs east` |
| Delete everything in Konnect and rebuild it | See [Rebuilding from nothing](#rebuilding-from-nothing) |
| Move or rename this folder | See below |

### Moving or renaming this folder

The containers mount files from this folder by its full path, so stop them first and recreate them after:

```bash
docker compose down
cd .. && mv kong-ai-gateway new-name && cd new-name
docker compose up -d
TF_WORKSPACE=east terraform -chdir=terraform plan
```

The plan should show no changes, because nothing in Konnect depends on the folder. If a folder with the
new name already exists, `mv` puts this one inside it, so check first. Move the whole folder: `certs/`,
`.env.gateway` and the `endpoints` files are not in Git, except the public certificate.

### Working from a fresh copy

Git holds the setup and its state, but not the secrets. After cloning the repository:

1. Copy `certs/data-plane.key` and `.env.gateway` from the original folder. Do not send them by chat or email.
2. Prepare Terraform and write the Konnect addresses:

   ```bash
   terraform -chdir=terraform init
   for region in east west; do
     TF_WORKSPACE=$region terraform -chdir=terraform output -raw endpoints > endpoints.$region.env
   done
   ```

3. Run `docker compose up -d`.

Do not run `terraform workspace new`. Both workspaces come with the state.

### Rebuilding from nothing

This deletes both gateways in Konnect, with their usage data, and creates them again from the files. Nothing
answers in between. The provider keys, the certificate and the Entra apps are not touched. Merge or close open
pull requests and approval issues first.

1. Delete both regions, and record it in Git:

   ```bash
   git checkout main
   git pull
   docker compose down
   read -s "KONNECT_TOKEN?Konnect token: "; export KONNECT_TOKEN; echo
   terraform -chdir=terraform init
   TF_WORKSPACE=east terraform -chdir=terraform destroy
   TF_WORKSPACE=west terraform -chdir=terraform destroy
   git add terraform/terraform.tfstate.d
   git commit -m "Destroy both regions"
   git push
   ```

2. Deploy `both` through GitHub, as in [Applying changes](#applying-changes).
3. The new gateways have new Konnect addresses, so write them again and start the containers:

   ```bash
   git pull
   for region in east west; do
     TF_WORKSPACE=$region terraform -chdir=terraform output -raw endpoints > endpoints.$region.env
   done
   docker compose up -d --force-recreate
   ```

Never delete the state files themselves. An empty state after `destroy` is correct.

### Add a model

Ask the app team for:

| Question | Field |
|---|---|
| What should the model be called? | The file name, which becomes the address `/<name>/v1` and the `model` in requests |
| Who is contacted about cost or problems? | `owner` |
| What is it for? | `description` |
| Which approved provider: `gemini`, `groq` or `nvidia`? | `provider` |
| Which of its models? | `versions`, with the name exactly as the provider writes it, and `default` for the usual one |
| How many tokens a minute does each app need? | `tokens_per_minute` of each version |
| How sensitive is the data they will send? | `data` |
| How long may one answer be? | `max_tokens`, which includes the model's thinking |
| Which apps may use it? A new app also needs its Entra client ID in `callers` in `terraform/main.tf`. | `callers` |

This example adds `support-chat`:

1. Copy the form on a new branch:

   ```bash
   git checkout main
   git pull
   git checkout -b add-support-chat
   cp models/_template.yaml models/support-chat.yaml
   ```

2. Fill it in:

   ```yaml
   owner: support-team@example.com
   description: Answers customer questions
   provider: groq
   data: internal
   max_tokens: 2048
   callers: [kong-api]
   default: 120b
   versions:
     120b:
       model: openai/gpt-oss-120b
       tokens_per_minute: 5000
   ```

3. Open a pull request. **Checks** refuses a file that breaks a rule, with the file name and the reason:

   ```bash
   git add models/support-chat.yaml
   git commit -m "Add support-chat"
   git push -u origin add-support-chat
   gh pr create --fill
   gh pr checks --watch
   ```

4. The platform team reviews it: does the model exist at the provider, is the cost acceptable, and may this data go to
   that company?
5. Merge it, deploy east as in [Applying changes](#applying-changes), and test it:

   ```bash
   bash test.sh "Say hello" support-chat east
   ```

6. Deploy west, then send the team their address, `/support-chat/v1`, and the name for the `model` field, `support-chat`.

| Rule | Why |
|---|---|
| `provider` is on the approved list | Teams cannot send data to an unknown company, and never handle a provider key |
| `confidential` data needs a provider approved for it. None is so far. | It leaves the company |
| `default` is one of the versions in the file | Apps that name no version always get an answer |
| `max_tokens` is from 1 to 4096 | Caps the cost of one answer |
| `tokens_per_minute` is from 500 to 100,000 | One app cannot flood a model |
| `callers` names registered apps | Only those apps can use the model |
| The name is not `chat`, `mcp`, `agents` or `v1` | Those addresses are taken |
| Unknown fields are refused | A spelling mistake cannot weaken a rule |

To remove a model, delete its file and approve with `approve east deletes`.

### Add or change a model version

One file holds all versions of a model. The app chooses which one it calls:

```yaml
# models/groq.yaml
default: 120b
versions:
  120b:
    model: openai/gpt-oss-120b
    tokens_per_minute: 5000
  20b:
    model: openai/gpt-oss-20b
    tokens_per_minute: 2000
```

| The app asks for | It gets |
|---|---|
| `groq` at `/groq/v1` | The default version, `120b` |
| `groq-120b` at `/groq-120b/v1` | Always `120b` |
| `groq-20b` at `/groq-20b/v1` | Always `20b` |

| Task | Change in the file |
|---|---|
| Add a version | Add it under `versions` |
| Change its token limit | Change `tokens_per_minute`. The old limit is replaced, so approve with `approve east deletes`. |
| Make it the usual one | Change `default`. Apps that name no version move to it. |
| Go back | Change `default` back |
| Remove a version | Tell the apps that name it, delete it, and approve with `approve east deletes` |

Test each version with `bash test.sh "Say hello" groq-20b east`. `callers`, `data` and `max_tokens` apply to all
versions. For a different provider, use a second file.

### Add an MCP server

Ask the app team for:

| Question | Field |
|---|---|
| What should the server be called? | The file name, which becomes `/mcp/<name>` |
| Who is contacted when it breaks? | `owner` |
| What does it do? | `description` |
| Where does it run? It must support Streamable HTTP and be reachable from the gateways. | `url` |
| How sensitive is its data? | `data` |
| Which tools are needed, and does each one read or change something? | `tools` |
| Which apps may use them? A new app also needs its Entra client ID in `callers` in `terraform/main.tf`. | `callers` |
| How many calls a minute are needed? | `limit_per_minute` |
| Does the server need its own key or login? | Not supported yet. Never put a key in the file. |

This example adds `orders`:

1. Copy the form on a new branch:

   ```bash
   git checkout main
   git pull
   git checkout -b add-orders
   cp mcp/_template.yaml mcp/orders.yaml
   ```

2. Fill it in. Tools that are not listed stay blocked:

   ```yaml
   owner: orders-team@example.com
   description: Look up and cancel orders
   url: https://orders-mcp.example.com/mcp
   data: internal
   limit_per_minute: 60
   callers: [kong-api]
   tools:
     - name: get-order
       access: read
     - name: cancel-order
       access: write
       callers: [kong-api]
   ```

3. Open a pull request. **Checks** refuses a file that breaks a rule, with the file name and the reason:

   ```bash
   git add mcp/orders.yaml
   git commit -m "Add orders"
   git push -u origin add-orders
   gh pr create --fill
   gh pr checks --watch
   ```

4. The platform team reviews it: is the server trusted, is each tool really `read` or `write`, and who needs it?
5. Merge it, deploy east as in [Applying changes](#applying-changes), and test it:

   ```bash
   python3 test-mcp.py orders east
   ```

   Only the listed tools may appear.

6. Deploy west, then send the team their address, `/mcp/orders`. To use the server in VS Code, Claude Code or Codex,
   add it to `.mcp.json` and `.codex/config.toml` too.

| Rule | Why |
|---|---|
| `owner` is an email address | Someone to call when it breaks |
| `url` uses HTTPS and a host name. Only `mcp-everything`, inside Docker, may use HTTP. | Requests cannot be read on the way |
| Tools that are not listed are blocked | A tool the team adds later is not open by accident |
| A `write` tool names its own callers | Changing data is a separate decision from reading it |
| `limit_per_minute` is from 1 to 600 | One app cannot overload the server. Each gateway counts separately. |
| Unknown fields are refused | A spelling mistake cannot weaken a rule |

To remove a server, delete its file and approve with `approve east deletes`.

### Add an agent

Ask the app team for:

| Question | Field |
|---|---|
| What should the agent be called? | The file name, which becomes `/agents/<name>` |
| Who is contacted when it breaks? | `owner` |
| What does it do? | `description` |
| Where does it run? The card must be at `/.well-known/agent-card.json` below this address. | `url` |
| How sensitive is the data it gets? | `data` |
| Does it only answer, or can it change, send or buy something? | `access` |
| How many calls a minute does each app need? | `limit_per_minute` |
| Which apps may use it? A new app also needs its Entra client ID in `callers` in `terraform/main.tf`. | `callers` |
| Does the agent need its own key or login? | Not supported yet. Never put a key in the file. |

Also ask, because the gateway cannot see it:

| Question | Why |
|---|---|
| When does it ask a person before acting? | It limits the damage of a mistake |
| Does it use our models and MCP servers through this gateway? | Otherwise these rules do not apply to it |
| What does it keep, and for how long? | The task may hold internal data |

This example adds `travel`:

1. Copy the form on a new branch:

   ```bash
   git checkout main
   git pull
   git checkout -b add-travel
   cp a2a/_template.yaml a2a/travel.yaml
   ```

2. Fill it in:

   ```yaml
   owner: travel-team@example.com
   description: Books business trips
   url: https://travel-agent.example.com
   data: internal
   access: write
   limit_per_minute: 30
   callers: [kong-api]
   ```

3. Open a pull request. **Checks** refuses a file that breaks a rule, with the file name and the reason:

   ```bash
   git add a2a/travel.yaml
   git commit -m "Add travel"
   git push -u origin add-travel
   gh pr create --fill
   gh pr checks --watch
   ```

4. The platform team reviews it. Look closest at agents with `access: write`.
5. Merge it, deploy east as in [Applying changes](#applying-changes), and test it:

   ```bash
   python3 test-agent.py travel east
   ```

6. Deploy west, then send the team their address, `/agents/travel`.

| Rule | Why |
|---|---|
| `owner` is an email address | Someone to call when it breaks |
| `url` uses HTTPS and a host name | Requests cannot be read on the way |
| `access` is `read` or `write` | The reviewer sees which agents can act |
| `callers` names registered apps | Only those apps can use the agent |
| `limit_per_minute` is from 1 to 600 | One app cannot overload the agent. Each gateway counts separately. |
| Unknown fields are refused | A spelling mistake cannot weaken a rule |

Apps can reach everything below `url`, not only the agent, so it should be a host that only runs the agent.
Changing a limit replaces its policy, so the plan can delete the old one and need `approve east deletes`. To remove
an agent, delete its file and approve the same way.

### Let another app in

1. Register the app in Entra ID, and add its name and application (client) ID to `callers` in `terraform/main.tf`:

   ```hcl
   callers = {
     kong-api    = "f23750c7-ecd1-4ab7-b9cd-18b340dd67eb"
     reports-app = "6763401a-61a3-4ab9-8157-e03daa93a9a4"
     support-app = "ITS-CLIENT-ID"
   }
   ```

2. Add its name to `callers` in the files of the models, MCP servers and agents it needs.
3. Open a pull request and deploy.

A registered app can use the default model `chat` straight away, and nothing else until a file names it.
`reports-app` is registered this way on purpose, and `bash test-access.sh` uses it to check that this holds.

To remove an app, take its name out of all files and out of `callers`, and approve with `approve east deletes`.

### Applying changes

Changes to `terraform/`, `models/`, `mcp/` and `a2a/` go through GitHub. The only secret it needs is `KONNECT_TOKEN`.

1. Make the change on a branch and open a pull request.
2. **Checks** validates the files, looks for leaked keys, and shows the plan of each region on the run's summary page.
3. Review the plan. Merge only when all three checks have passed: one for the files, and one plan per region.
4. **Plan:** start **Actions > Deploy to Konnect > Run workflow** and choose a region. It opens an issue with
   the plan, assigned to whoever started it. Nothing changes in Konnect yet.

   | Region | What it plans |
   |---|---|
   | `east` | East only. After applying, test it with `bash test.sh "Say hello" groq east`. |
   | `west` | West only. Do this once east is fine. |
   | `both` | Both in one plan. When applied, west starts only if east succeeded. |

5. **Decide:** read the plan in the issue and answer with one of these comments:

   | Comment | What happens |
   |---|---|
   | `approve east`, `approve west` or `approve both` | Checks everything again, applies exactly that plan, commits the new state to `main`, and closes the issue |
   | `approve east deletes` | The same, for a plan that deletes or replaces something. Use the region of the plan. |
   | `reject` | Closes the issue and changes nothing |

   The result is written in the issue, so it keeps a record of who decided what. Other comments are ignored,
   so the plan can be discussed there. The region must be the one in the issue.

6. Run `git pull` before the next change, to get the new state.

The same from the terminal:

```bash
gh workflow run deploy.yml -f region=east          # or west, or both
gh run watch
gh issue list --label konnect-plan
gh issue view ISSUE_NUMBER
gh issue comment ISSUE_NUMBER --body "approve east"
gh run watch
git pull
```

A plan expires after 3 days. If a check or deployment fails, `gh run view --log-failed | tail -40` shows the error.

Until west is deployed too, the regions differ, and the load balancer can send a caller to either one.
Pull requests show what is still waiting for each region.

Before asking, the pipeline checks the plan and shows the result in the issue. If a check fails, the plan cannot
be approved. Pull requests run the same checks, except the last one:

| Check | Protects against |
|---|---|
| Every model requires an Entra ID login, and all but the default name the apps that may use them | A model that anyone can use |
| Every model has a limit of 4,096 tokens or less per answer | Unexpected cost |
| Every model limits the tokens a minute of each app, counted for both regions together | One app using up a model for everyone |
| Every question to a model is checked for secrets, card numbers and known attacks | A key or card number sent to a provider |
| Emails and phone numbers are hidden from every model, and never logged | Personal data sent to a provider |
| Every model gets the company rules | A model that invents sources, or changes placeholders |
| Logs hold no questions, answers, keys or addresses of people | Private data in Datadog, where many people can read it |
| Models call only allowed providers, over HTTPS | Sending questions to an unknown company |
| Every MCP server needs a login, blocks unlisted tools, and has a limit and a log | A tool that anyone can use, or use without a trace |
| Every provider has a key, and only as a reference to the vault | A model that cannot answer, or a key in the state or in an issue |
| Every agent needs a login, names its apps, uses HTTPS and has a limit | An agent that anyone can use, or use without end |
| Every model, MCP server and agent removes the caller's token | Another company receiving a token for this gateway |
| East already has this version, for a plan for west | A change that was never tried |

To allow a new provider or a higher limit, change the rules in `ci/check_plan.py` in the same pull request.

| Safeguard | Why |
|---|---|
| Nothing is applied without an approved plan | Someone has read the changes first |
| A plan is refused if the files or the state changed after it was made, and works only once | What is applied is what was reviewed |
| Only people with write access can decide | Others may comment, but not deploy |
| A plan that deletes or replaces something needs `deletes` in the comment | An edit should not remove something by surprise |
| When something is deleted, the models move first and the old item is deleted after | Otherwise the model would still use what is being deleted |
| It stops if a state file is missing | Terraform would create a second AI Gateway |
| One deployment at a time | State in Git has no lock |
| The state is committed even if the apply fails partway | Terraform must know what it already created |

The pipeline covers Konnect only. The gateways run on this Mac, which GitHub cannot reach, so changes to
`compose.yaml` or `haproxy.cfg` still need `docker compose up -d` here, and so does `bash test.sh`.

**By hand**, if GitHub is unavailable. Run `git pull` first, and commit the state afterwards:

```bash
export TF_WORKSPACE=east
terraform -chdir=terraform plan -out=saved.tfplan
terraform -chdir=terraform apply saved.tfplan
unset TF_WORKSPACE
```

Each saved plan works once. To replace something the models and MCP servers use, such as the login, first run
both commands with `-target=konnect_ai_gateway_model.chat -target=konnect_ai_gateway_model.by_name -target=konnect_ai_gateway_mcp_server.team -target=konnect_ai_gateway_agent.team`
added to the plan, then run them again without it.

The certificate is valid for 365 days. To replace it, run build step 1, deploy `both` with the comment `approve both deletes`,
then `docker compose up -d --force-recreate`. The gateways disconnect from Konnect in between, but keep
answering with the setup they have.

## 7. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `503` with a region, JSON error "high demand" | Gemini is busy. It can affect either region, because both use the same provider. | Try again, or choose `groq` |
| `503` without a region, HTML page "No server is available" | No gateway is ready. After a start they need about 30 seconds. | Wait, then `docker compose ps` and `docker compose logs east` |
| `no configuration file provided` | The command ran outside the project folder | Run it in the folder that holds `compose.yaml` |
| `Choose a region first` | No Terraform workspace is selected | `export TF_WORKSPACE=east`, or `west` |
| `Error asking for state migration action` on GitHub | A `backend "local"` block in `terraform/main.tf`. With a region selected, a fresh checkout then asks a question that nobody can answer. | Leave the block out. The state is found without it. |
| `Backend initialization required` | The backend settings changed since the last `init` | `rm -rf terraform/.terraform`, then `terraform -chdir=terraform init`. This does not touch the state. |
| Terraform plans to add everything again | It cannot find the region's file in `terraform/terraform.tfstate.d/` | Do not apply. Restore the state file first. |
| `404` | The address does not exist, or the `model` field does not belong to it | Use a pair from [Models](#models) |
| `401` | The token is missing, expired or meant for another API, or its app is not a consumer | Get a new token, and check `callers` |
| `403` from `/mcp/...` | The tool is not listed in that server's file, or the app is not in its `callers` | Change the file in `mcp/`, then deploy |
| `403` from `/agents/...` | The app is not in `callers` in that agent's file | Add it, then deploy |
| `403` with `error code: 1010`, from Groq or from `/agents/...` | The website protection of the provider or agent, not the gateway. It refuses programs that do not say who they are. | Send a `User-Agent` header with the name of the app |
| `400`, `the sanitizer could not inspect the whole text` | The gateway got no usable answer from the container `ai-pii`. If it happens for every question, it is not running, or still starting. | `docker compose up -d pii`, then `docker compose logs pii`. If it happens now and then, run `python3 test-pii.py --steady`. |
| `PLACEHOLDER0` in an answer | The model changed the placeholder, so the gateway could not put the value back. The company rules ask it not to. | Ask again, or make the rule in `terraform/company-rules.yaml` stricter |
| No logs in Datadog | The key or the site is wrong, or the gateways started before the key was in `.env.gateway` | Check the key as in [Build](#4-build), recreate the gateways, then `docker compose logs east \| grep http-log` |
| `400`, `prompt pattern is blocked`, for a question that looks normal | It matches a pattern of the [guardrails](#guardrails), or an earlier message in the conversation does | Reword it or remove that message. If the pattern is too strict, change it. |
| `429` from `/agents/...` | The limit in the agent's file, or the agent's own limit | Wait, or raise `limit_per_minute` |
| `test-tokens.sh` says that west still answers | The regions do not share the count | Check `docker compose exec redis redis-cli ping`, and that the policy has `custom_id` and a `sync_rate` of 1 |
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
| Answer cut short, `finish_reason: length` | It reached `max_tokens`, which includes thinking | Raise `max_tokens` in the model's file in `models/`, or in `terraform/main.tf` for `chat` |
| Connection refused, `ECONNREFUSED` | The load balancer is not running, or Postman runs in a browser without its desktop agent | `docker compose up -d`, or use the Postman app |

After changing the provider version, record its fingerprints for this Mac and for GitHub, and commit the
lock file:

```bash
terraform -chdir=terraform init -upgrade
terraform -chdir=terraform providers lock -platform=darwin_arm64 -platform=linux_amd64
```

## 8. Design decisions and known gaps

| Decision | Reason | Trade-off |
|---|---|---|
| AI Gateway 2.x, not AI plugins on the API gateway | Providers and models are separate entities, and the API gateway is unaffected | decK does not manage it in Konnect |
| Terraform for Konnect | Changes are reviewed as a plan, and removed items are deleted | Its state must be protected and kept current |
| One address per model, chosen by the caller | Each app decides on quality, speed and cost | The caller must handle a busy provider |
| No automatic switch to another model | An app gets exactly the model it asked for, and its question goes to one company only | When a provider is busy or out of quota, its models return an error, `chat` included |
| One file per model, MCP server and agent | App teams fill in a form and need no Terraform | A new field needs a change in `models.tf`, `mcp.tf` or `a2a.tf` |
| MCP requests are passed through | The app team keeps control of its server and tools | The gateway supports only servers that use Streamable HTTP |
| Approval in an issue | GitHub's own approval step needs a public repository or an Enterprise plan | Anyone who can write to the repository can approve, including the author |
| Docker Compose for the gateways | Keeps the provider keys out of the Terraform state | Two tools to run |
| One control plane per region | A change reaches one region at a time, so a bad one can be caught in east | Two deployments, and the regions can differ in between |
| Entra ID tokens, not API keys | Short-lived, managed centrally, and no caller secret in the gateway | Callers must request tokens |
| The API gateway's Entra app is reused | Nothing new to register | One token works on both gateways |
| Readiness check on `/status/ready` | A gateway gets traffic only once it has its setup | Does not detect a failing provider |
| Another region is tried only if the connection fails | A question is never sent, or paid for, twice | An error from a provider goes back to the app |
| Token limits per minute, not per day | Protects a model from one busy app, and nobody is locked out for long | Does not cap the cost of a day |
| One count for both regions | The load balancer sends an app to both, so with separate counts it could use twice its limit | Both regions depend on one Redis, and learn about each other about a second late |
| A limit for each version | Versions differ in price and speed | An app that uses two versions has two limits |
| One policy for everything removes the callers' tokens, and each model or agent has one policy of its own | Nothing can be published without the token rule. Konnect does not keep the order of several policies, which Terraform reports as a change every time. | A further rule for one model must also become a policy for everything, or replace its limit |
| One guardrail for all models, set by the platform team | A new model is covered without doing anything | A team cannot have softer or stricter patterns of its own |
| Personal data is hidden, not blocked | People can use a model for emails and calls without changing the question | No streaming, and one more container to run |
| Without the PII service, models refuse questions | Personal data never leaves by accident | It is one more thing that can stop the models |
| One set of company rules for all models | Same behaviour everywhere, and app teams write only what is special to their app | Costs tokens on every question, and a model can still ignore a rule |
| Logs go from Kong to Datadog directly | No agent to run, and the key stays with the gateways | Datadog charges by the number of log entries, and there are no metrics of the containers |
| `max_tokens` of 4096 | Caps the cost of one answer | Long answers can be cut short |

| Gap | Effect | Next step |
|---|---|---|
| VS Code, Claude Code and Codex use the token of an app | It must be renewed by hand every hour, and the logs do not show who used a tool | Build the [sign-in per person](#planned-sign-in-per-person) |
| MCP servers and agents that need their own login are not supported | Only open or internal ones can be added | Add a vault reference, as for the providers |
| `read` and `write` are what the app team says | The gateway cannot tell what a tool or an agent does | Check it during the review |
| No limit per day or in money | 5,000 tokens a minute can still be 7.2 million a day | Add a second limit with a longer window |
| Redis runs once, without TLS or a password | Enough inside Docker on one machine only. Without it, each region counts on its own. | A managed Redis with a copy in the other region |
| Guardrails know only fixed patterns, and only in questions | Reworded attacks and harmful answers get through | Add a safety model |
| Names and addresses are not hidden | They reach the provider | Add `general` for models that work with customer data, if hiding places is acceptable there |
| Nobody is told when something goes wrong | The logs are in Datadog, but without a dashboard or alerts | Add both, first for the PII service and for unusual cost |
| Both regions share one PII service | If it stops, the models stop in both regions | One in each region, with more than one copy |
| Providers retire models, and nothing here warns about it | `410` until the model is changed | Check the provider's model list now and then, or run `test.sh` for each model on a schedule |
| Plain HTTP on `localhost` | Tokens travel unencrypted. Acceptable on one machine only. | Add TLS to the load balancer |
| The pipeline does not test the live gateway | It checks the setup, not the answers | Run `bash test-all.sh` after a deployment, or host the gateways where GitHub can reach them |

### Planned: sign-in per person

**Not built yet.** Today VS Code, Claude Code and Codex use the token of the app `kong-api`, so the logs cannot show who used
a tool. In this design, each person uses a token of their own:

1. The person signs in once with their own Entra ID account: `az login`.
2. The tool gets a token for this gateway from the Azure CLI. It belongs to the person, not to an app.
3. The gateway reads the person's object ID (`oid`) from the token and finds the matching consumer, such as `srinivas`.
4. The usual rules apply: only the listed models, tools and agents. Konnect records the call under that consumer.

| What has to change | How |
|---|---|
| The Entra app `kong-api` | Add a permission that people can use, and allow the Azure CLI to ask for it |
| `consumer_claims` in `terraform/main.tf` | Match on `oid` instead of `azp`. Both people and apps have one, so the apps move to their object ID too. |
| People | A list in Terraform with each person's name and object ID, in one group such as `developers` |
| `callers` in the YAML files | `developers` can be named like an app |
| Claude Code and Codex | A small helper command gives them a fresh token when they connect, so nobody renews it by hand |
| VS Code | Takes the token from the environment, so it still needs a restart after about an hour |

| Decision | Reason |
|---|---|
| `az login`, not the browser sign-in built into the tools | They send Entra ID a `resource` value that it often refuses (`AADSTS9010010`). It would need an extra service in between. |
| Object ID, not the email address | An email address can change or be given to someone else |
| No shared client secret on laptops | Someone who leaves loses access with their Entra ID account |

Still to test: that a person's token works through the gateway, and that Konnect shows the person's name.
