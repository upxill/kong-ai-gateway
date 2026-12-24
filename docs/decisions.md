# Design decisions and known gaps

[Back to the README](../README.md)

| Decision | Reason | Trade-off |
|---|---|---|
| AI Gateway 2.x, not AI plugins on the API gateway | Providers and models are separate entities, and the API gateway is unaffected | decK does not manage it in Konnect |
| Terraform for Konnect | Changes are reviewed as a plan, and removed items are deleted | Its state must be protected and kept current |
| One address per model, chosen by the caller | Each app decides on quality, speed and cost | The caller must handle a busy provider |
| No automatic switch to another model | An app gets exactly the model it asked for, and its question goes to one company only | When a provider is busy or out of quota, its models return an error, `chat` included |
| One file per app, model, MCP server and agent | App teams fill in a form and need no Terraform | A new field needs a change in the Terraform file of the same name |
| MCP requests are passed through | The app team keeps control of its server and tools | The gateway supports only servers that use Streamable HTTP |
| Approval in an issue | GitHub's own approval step needs a public repository or an Enterprise plan | Anyone who can write to the repository can approve, including the author |
| Docker Compose for the gateways | Keeps the provider keys out of the Terraform state | Two tools to run |
| One control plane per region | A change reaches one region at a time, so a bad one can be caught in east | Two deployments, and the regions can differ in between |
| The Entra IDs are in `settings.yaml` | Terraform, the plan checks and the tests use the same values | A wrong value is wrong everywhere, so the pull request is the place to notice it |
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
| Providers retire models, and nothing here warns about it | `410` until the model is changed | Check the provider's model list now and then, or run `tests/test.sh` for each model on a schedule |
| Plain HTTP on `localhost` | Tokens travel unencrypted. Acceptable on one machine only. | Add TLS to the load balancer |
| The pipeline does not test the live gateway | It checks the setup, not the answers | Run `bash tests/test-all.sh` after a deployment, or host the gateways where GitHub can reach them |

## Planned: sign-in per person

**Not built yet.** Today VS Code, Claude Code and Codex use the token of the app `kong-api`, so the logs cannot show who used
a tool. In this design, each person uses a token of their own:

1. The person signs in once with their own Entra ID account: `az login`.
2. The tool gets a token for this gateway from the Azure CLI. It belongs to the person, not to an app.
3. The gateway reads the person's object ID (`oid`) from the token and finds the matching consumer, such as `srinivas`.
4. The usual rules apply: only the listed models, tools and agents. Konnect records the call under that consumer.

| What has to change | How |
|---|---|
| The Entra app `kong-api` | Add a permission that people can use, and allow the Azure CLI to ask for it |
| `consumer_claims` in `terraform/login.tf` | Match on `oid` instead of `azp`. Both people and apps have one, so the apps move to their object ID too. |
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
