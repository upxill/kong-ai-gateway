# Protection

[Back to the README](../README.md)

What the gateways do for every model, without the app teams having to do anything.

## Token limits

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

## Guardrails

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

## Personal data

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

## Company rules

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
