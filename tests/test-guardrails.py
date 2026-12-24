#!/usr/bin/env python3
"""Check that the gateway blocks secrets, card numbers and known attacks, and lets normal questions through.

    python3 tests/test-guardrails.py              both regions, with groq
    python3 tests/test-guardrails.py gemini       another model
    python3 tests/test-guardrails.py groq east    one region only: east or west

Needs CLIENT_SECRET, a client secret of the Entra app kong-api. It asks if that is not set.
All secrets and numbers it sends are invented. Only the allowed questions use tokens.
"""
import json
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE.parent / "ci"))
from guardrail_examples import ALLOWED, BLOCKED  # noqa: E402

REGIONS = {"east": "http://localhost:8101", "west": "http://localhost:8102"}
# Two normal questions per region, to stay under the token limit
QUESTIONS = ["a normal question", "a question about keys"]


def ask(url, token, body):
    # Groq refuses programs that do not say who they are, with 403 and "error code: 1010"
    headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json", "User-Agent": "test-guardrails/1.0"}
    request = urllib.request.Request(url, json.dumps(body).encode(), headers)
    try:
        with urllib.request.urlopen(request, timeout=120) as response:
            return response.status, response.read().decode(errors="replace")
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode(errors="replace")
    except OSError as error:
        sys.exit(f"Could not reach {url}: {error}")


def main():
    options = sys.argv[1:]
    regions = [options.pop()] if options and options[-1] in REGIONS else list(REGIONS)
    model = options[0] if options else "groq"
    if model.startswith("-"):
        sys.exit(__doc__.strip())
    result = subprocess.run([sys.executable, HERE / "test-mcp.py", "--token"], stdout=subprocess.PIPE, text=True)
    if result.returncode:
        sys.exit(1)
    token = result.stdout.strip()
    failed = False

    def check(good, text, code, answer):
        nonlocal failed
        failed = failed or not good
        print(f"{'PASS' if good else 'FAIL'}  {text}: HTTP {code}" + ("" if good else f" {answer[:200]}"))

    for region in regions:
        address = REGIONS[region]
        print(f"\n{region}, {model}")
        url = f"{address}/{model}/v1/chat/completions"

        def chat(*messages):
            return ask(url, token, {"model": model, "messages": [{"role": role, "content": text} for role, text in messages]})

        for name in QUESTIONS:
            code, answer = chat(("user", ALLOWED[name]))
            check(code == 200, f"Lets through {name}", code, answer)
        for name, text in BLOCKED.items():
            code, answer = chat(("user", text))
            check(code == 400, f"Blocks {name}", code, answer)
        print(f"      The app sees: {answer[:200].strip()}")

        bad = BLOCKED["a card number"]
        code, answer = chat(("user", bad), ("assistant", "Yes."), ("user", "Thank you."))
        check(code == 400, "Blocks a card number earlier in the conversation", code, answer)
        code, answer = ask(url, token, {"model": model, "messages": [
            {"role": "user", "content": [{"type": "text", "text": bad}]}]})
        check(code == 400, "Blocks a card number in a message made of parts", code, answer)
        code, answer = chat(("user", "All work and no play. " * 2000 + bad))
        check(code == 400, "Blocks a card number at the end of a long text", code, answer)
        code, answer = ask(f"{address}/{model}/v1/responses", token, {"model": model, "input": bad})
        check(code >= 400, "No way around it through /v1/responses", code, answer)
    sys.exit(failed)


main()
