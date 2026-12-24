# Models

[Back to the README](../README.md)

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
| `/v1/chat/completions` | `chat` | `gemini-4-hydrogen` | Google Gemini. The default, for every registered app. Set in `terraform/models.tf`. |

The address and the `model` field must belong together: `groq` at `/gemini/v1` is refused. Apps never see the
real model, so the default version can change without changing any app.

## Add a model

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
| Which apps may use it? A new app [needs a file in `apps/`](apps.md#add-an-app) first. | `callers` |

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
5. Merge it, deploy east as in [Applying changes](deployments.md), and test it:

   ```bash
   bash tests/test.sh "Say hello" support-chat east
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

## Add or change a model version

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

Test each version with `bash tests/test.sh "Say hello" groq-20b east`. `callers`, `data` and `max_tokens` apply to all
versions. For a different provider, use a second file.
