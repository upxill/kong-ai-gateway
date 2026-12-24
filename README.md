# Kong AI Gateway

One door to AI models, tools and agents, with one login. The gateway decides who may use what, limits the tokens of each
app, hides personal data, blocks leaked keys, and holds the providers' keys. It runs in two regions at the same time.

App teams add an app, a model, an MCP server or an agent with **one YAML file**. They need no Terraform.

![An app logs in with Entra ID and calls a load balancer, which shares requests between two Kong AI Gateways, east and west. Each takes seven steps, from checking the login to calling the model, MCP server or agent. Both share one token count in Redis, and send logs to Datadog. A longer description is in docs/architecture.md.](docs/ai-gateway-overview.svg)

The diagram plays three scenes: a normal day, east is down, and the token limit is used up. [How it works in detail](docs/architecture.md)

## What it does

| | |
|---|---|
| **One address for each model** | The app chooses the model and the version, such as `/groq/v1` or `/groq-20b/v1`. [Models](docs/models.md) |
| **MCP servers and A2A agents** | Only listed apps get in, and only listed tools can be used. [MCP servers](docs/mcp-servers.md), [Agents](docs/agents.md) |
| **One token limit for both regions** | An app cannot use its limit twice. [Token limits](docs/protection.md#token-limits) |
| **Personal data stays inside** | Emails and phone numbers are hidden from the provider, and put back in the answer. [Personal data](docs/protection.md#personal-data) |
| **Leaked keys and known attacks are blocked** | Before the question leaves the gateway. [Guardrails](docs/protection.md#guardrails) |
| **The same company rules for every model** | Also for one that is added tomorrow. [Company rules](docs/protection.md#company-rules) |
| **Logs without content** | Who used what, how much and how fast, but never the question or the answer. [Logs](docs/logs.md) |
| **Changes need approval** | A plan, 12 automatic checks, and a comment in a GitHub issue. [Deployments](docs/deployments.md) |

**Scope:** a proof of concept that runs on one laptop. It shows behaviour, not production availability. What is missing, and why,
is in [Decisions and gaps](docs/decisions.md).

## Quick start

You need Docker Desktop, Terraform 1.7 or later, a Konnect account, an app in Entra ID, and keys for the providers.

| You have | Start here |
|---|---|
| Nothing yet | [Build it from nothing](docs/setup.md#build) |
| A clone of this repository, and the gateways exist in Konnect | [Working from a fresh copy](docs/setup.md#working-from-a-fresh-copy) |
| Everything set up | The commands below |

```bash
docker compose up -d
bash tests/test.sh "Say hello"
```

It asks for the client secret of the app `kong-api`, and prints the answer and the region it came from.

```bash
bash tests/test-all.sh
```

This runs every test in about 5 minutes, and shows one line for each. [What each test proves](docs/testing.md)

## Add something

Copy the form, fill it in, and open a pull request. The pipeline refuses a file that breaks a rule, and says why.

| What | Form | Guide |
|---|---|---|
| An app that may call the gateway | `apps/_template.yaml` | [Add an app](docs/apps.md#add-an-app) |
| A model | `models/_template.yaml` | [Add a model](docs/models.md#add-a-model) |
| A version of a model | The model's own file | [Add or change a version](docs/models.md#add-or-change-a-model-version) |
| An MCP server | `mcp/_template.yaml` | [Add an MCP server](docs/mcp-servers.md#add-an-mcp-server) |
| An agent | `a2a/_template.yaml` | [Add an agent](docs/agents.md#add-an-agent) |

For example, this is a whole model:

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

## Deploy

1. Merge the pull request once its checks have passed.
2. Start **Actions > Deploy to Konnect** for `east`. It opens an issue with the plan. Nothing has changed yet.
3. Read the plan, and answer `approve east` in the issue.
4. Test east, then do the same for `west`. The pipeline refuses west until east has the change.

[The whole process, its checks and safeguards](docs/deployments.md)

## What is where

```
apps/  models/  mcp/  a2a/   One YAML file for each app, model, MCP server and agent
settings.yaml                The Entra ID tenant and app, for Terraform and the tests
terraform/                   Everything in Konnect
tests/                       One script for each promise above
ci/                          The checks and steps of the pipeline
compose.yaml  haproxy.cfg    The containers and the load balancer
aks.sh                       The same containers in Azure
docs/                        The guides
```

**No key is ever in Git or in Terraform.** They stay in `.env.gateway` on the machine that runs the gateways. The Terraform state
is in Git, and holds only references. [Credentials](docs/architecture.md#credentials)

## All guides

| | |
|---|---|
| Understand it | [Architecture](docs/architecture.md), [Protection](docs/protection.md), [Logs](docs/logs.md), [Decisions and gaps](docs/decisions.md) |
| Use it | [Apps, curl and Postman](docs/apps.md), [Models](docs/models.md), [MCP servers, also in VS Code, Claude Code and Codex](docs/mcp-servers.md), [Agents](docs/agents.md) |
| Run it | [Setup](docs/setup.md), [Deployments](docs/deployments.md), [Testing](docs/testing.md), [Operations and troubleshooting](docs/operations.md), [Azure](docs/azure.md) |
