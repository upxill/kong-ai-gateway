# Testing

[Back to the README](../README.md)

Run all commands in the project folder. Each script in `tests/` proves one promise of the gateway.

**Everything at once**, in about 5 minutes, after a deployment or a change of the containers:

```bash
bash tests/test-all.sh          # or: bash tests/test-all.sh west
```

It asks once for the secret of `kong-api`, runs all tests below that need no change to the containers, and shows one line
for each. Tests 3, 4 and 18, which stop a container, and test 19 are not in it.

**One by one:**

```bash
docker compose ps
read -s "CLIENT_SECRET?kong-api secret: "; export CLIENT_SECRET; echo
bash tests/test.sh "Say hello"
bash tests/test.sh "Say hello"
```

| # | Test | Expected |
|---|---|---|
| 1 | `docker compose ps` | `ai-east`, `ai-west`, `ai-lb`, `ai-redis`, `ai-pii` and `mcp-everything` running |
| 2 | `tests/test.sh` twice | `200`, from a different region each time |
| 3 | `docker compose stop east`, then `tests/test.sh` | `200` from west |
| 4 | `docker compose start east`, wait 20 seconds, then `tests/test.sh` twice | East answers again |
| 5 | The request below, without a token | `401` |
| 6 | `bash tests/test-access.sh`, then `bash tests/test-access.sh west` | `PASS` on every line: an app that no file names gets only `chat` |
| 7 | `bash tests/test.sh "Say hello" gemini`, then `groq` and `nvidia` | `200`, with the real model in the `model` field of the answer |
| 8 | `bash tests/test.sh "Say hello" groq east`, then `groq west` | `200` from that region, without the load balancer |
| 9 | `bash tests/test.sh "Say hello" groq-20b` | `200`, with `openai/gpt-oss-20b` in the `model` field |
| 10 | `python3 tests/test-mcp.py everything` | Only `echo` is listed |
| 11 | `python3 tests/test-mcp.py everything echo message=hello` | `Echo: hello` |
| 12 | `python3 tests/test-mcp.py everything get-sum a=2 b=3` | `403`: the server has this tool, but it is not allowed |
| 13 | `python3 tests/test-agent.py ny-law "What is the statute of limitations for breach of contract in New York?"` | An answer with sources, and `State: completed` |
| 14 | `bash tests/test-tokens.sh` | `PASS` on every line: after using up `groq-20b` in east, west refuses it too |
| 15 | `bash tests/test-token-removal.sh` | `PASS`: no request reached the MCP test server with a token |
| 16 | `python3 tests/test-guardrails.py` | `PASS` on every line, for both regions |
| 17 | `python3 tests/test-pii.py` | `PASS` on every line, for both regions. It asks 14 questions, and waits when the provider's free plan allows fewer in a minute. |
| 18 | `docker compose stop pii`, then `python3 tests/test-pii.py --down`, then `docker compose start pii` | `PASS`: questions are refused while the container is down |
| 19 | `python3 tests/test-pii.py --steady` | `PASS` on every line: the container answers every question, one by one, 20 at once, and after a pause. Uses no tokens. |
| 20 | `python3 tests/test-rules.py` | `PASS` on every line, for both regions |
| 21 | **Checks** on a pull request without changes to `terraform/`, `settings.yaml`, `apps/`, `models/`, `mcp/` or `a2a/` | No changes, for both regions |

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://localhost:8000/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model": "chat", "messages": [{"role": "user", "content": "Hello"}]}'
```
