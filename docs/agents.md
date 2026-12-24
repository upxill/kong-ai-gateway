# Agents

[Back to the README](../README.md)

Each file in `a2a/` publishes one A2A agent at `/agents/<file name>`. A model answers and an MCP server offers
tools, but an agent takes a whole task and decides by itself how to do it. The app team runs the agent.

| Address | Agent | What it does |
|---|---|---|
| `/agents/ny-law` | Lex.NY, a public agent for legal research | Answers questions about New York law with links to its sources, and checks citations. Not legal advice. |
| `/agents/agent-tools` | Agent Tools Research, a public AI analyst | Answers questions about AI tools, at most 20 an hour |

The gateway requires an Entra ID token, allows only the listed apps, limits calls and removes the caller's token. An
app can use the whole agent or nothing: the gateway cannot allow single skills, or see what the agent does itself.

## Add an agent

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
| Which apps may use it? A new app [needs a file in `apps/`](apps.md#add-an-app) first. | `callers` |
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
5. Merge it, deploy east as in [Applying changes](deployments.md), and test it:

   ```bash
   python3 tests/test-agent.py travel east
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

## Test an agent

`tests/test-agent.py` reads the agent's card to find out which A2A version it speaks, and sends it a task. It waits up to
a minute for a longer task.

```bash
python3 tests/test-agent.py ny-law
python3 tests/test-agent.py ny-law "What is the statute of limitations for breach of contract in New York?"
python3 tests/test-agent.py agent-tools "What share of MCP servers actually work?"
```

| Command | Expected |
|---|---|
| Only the agent's name | Its card, with the skills it offers |
| A name and a task | Its answer, and `State: completed` |

Add `east` or `west` at the end to test one region. The card should show the address of the gateway. If it shows the
agent's own address, apps that follow the card would go around the gateway, so give them the address `/agents/<name>`.
