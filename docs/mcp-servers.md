# MCP servers

[Back to the README](../README.md)

Each file in `mcp/` publishes one server at `/mcp/<file name>`. The app team runs the server, and the gateway
passes requests on to it.

| Address | Server | Tools allowed |
|---|---|---|
| `/mcp/everything` | The official MCP test server, in the container `mcp-everything` | `echo` |
| `/mcp/microsoft-learn` | Microsoft Learn, on the internet | `microsoft_docs_search`, `microsoft_docs_fetch` |
| `/mcp/deepwiki` | DeepWiki, documentation for public GitHub projects, on the internet | `read_wiki_structure`, `read_wiki_contents` |

The gateway requires an Entra ID token, allows only the listed tools and callers, limits tool calls, and logs
who used which tool, but not what they sent. It removes the caller's token before passing a request on.

## Add an MCP server

Ask the app team for:

| Question | Field |
|---|---|
| What should the server be called? | The file name, which becomes `/mcp/<name>` |
| Who is contacted when it breaks? | `owner` |
| What does it do? | `description` |
| Where does it run? It must support Streamable HTTP and be reachable from the gateways. | `url` |
| How sensitive is its data? | `data` |
| Which tools are needed, and does each one read or change something? | `tools` |
| Which apps may use them? A new app [needs a file in `apps/`](apps.md#add-an-app) first. | `callers` |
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
5. Merge it, deploy east as in [Applying changes](deployments.md), and test it:

   ```bash
   python3 tests/test-mcp.py orders east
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

## Test an MCP server

`tests/test-mcp.py` gets a token, starts an MCP session and lists or uses tools, as an AI app would. It asks for the
client secret if `CLIENT_SECRET` is not set.

```bash
python3 tests/test-mcp.py deepwiki
python3 tests/test-mcp.py deepwiki read_wiki_structure repoName=Kong/kong
python3 tests/test-mcp.py deepwiki ask_wiki_question repoName=Kong/kong question="What is Kong?"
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

## Use the MCP servers in VS Code, Claude Code and Codex

The settings are in the project folder and hold no secrets. Each tool reads the token from the variable `KONG_TOKEN`.

| Tool | Settings |
|---|---|
| Claude Code, VS Code | `.mcp.json` |
| Codex | `.codex/config.toml` |

First get a token. The secret is asked for and not stored:

```bash
unset CLIENT_SECRET
export KONG_TOKEN=$(python3 tests/test-mcp.py --token)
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
| No servers in the list | The tool was not started in the project folder, or the folder is not trusted |

After onboarding a server, add it to `.mcp.json` and `.codex/config.toml` too.

These tools act on what a server returns, so read a tool call before approving it. Everyone who uses this setup
appears in the logs as the app `kong-api`, not under their own name. See
[Planned: sign-in per person](decisions.md#planned-sign-in-per-person).
