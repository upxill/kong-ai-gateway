# Logs in Datadog

[Back to the README](../README.md)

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
