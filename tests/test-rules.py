#!/usr/bin/env python3
"""Check that every model gets the company rules, and that an app's own instructions still count.

    python3 tests/test-rules.py              both regions, with groq
    python3 tests/test-rules.py gemini       another model
    python3 tests/test-rules.py groq east    one region only: east or west

Needs CLIENT_SECRET, a client secret of the Entra app kong-api. It asks if that is not set. Uses real tokens.
"""
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

REGIONS = {"east": "http://localhost:8101", "west": "http://localhost:8102"}
RULES = ("Were you given company rules that say what to do with words such as PLACEHOLDER0? "
         "Answer only YES or NO.")
OWN = ("system", "The colour of our team is teal.")


def main():
    options = sys.argv[1:]
    regions = [options.pop()] if options and options[-1] in REGIONS else list(REGIONS)
    model = options[0] if options else "groq"
    if model.startswith("-"):
        sys.exit(__doc__.strip())
    result = subprocess.run([sys.executable, Path(__file__).resolve().parent / "test-mcp.py", "--token"],
                            stdout=subprocess.PIPE, text=True)
    if result.returncode:
        sys.exit(1)
    # Groq refuses programs that do not say who they are, with 403 and "error code: 1010"
    headers = {"Authorization": f"Bearer {result.stdout.strip()}", "Content-Type": "application/json",
               "User-Agent": "test-rules/1.0"}
    failed = False

    def ask(region, *messages):
        """Returns the HTTP code, the answer and the tokens of the question."""
        body = json.dumps({"model": model, "messages": [{"role": role, "content": text} for role, text in messages]})
        request = urllib.request.Request(f"{REGIONS[region]}/{model}/v1/chat/completions", body.encode(), headers)
        for _ in range(5):
            try:
                with urllib.request.urlopen(request, timeout=120) as response:
                    answer = json.load(response)
                    return response.status, answer["choices"][0]["message"]["content"].strip(), answer["usage"]["prompt_tokens"]
            except urllib.error.HTTPError as error:
                if error.code != 429:
                    return error.code, error.read().decode(errors="replace"), 0
                print("      Too many questions in a minute, waiting 20 seconds")
                time.sleep(20)
            except (KeyError, IndexError, AttributeError, ValueError):
                return 200, "an answer without text", 0
            except OSError as error:
                sys.exit(f"Could not reach {region}: {error}")
        return 429, "Still too many questions", 0

    def check(good, text, code, answer):
        nonlocal failed
        failed = failed or not good
        print(f"{'PASS' if good else 'FAIL'}  {text}" + ("" if good else f": HTTP {code} {answer[:300]}"))

    for region in regions:
        print(f"\n{region}, {model}")
        code, answer, tokens = ask(region, ("user", RULES))
        check(code == 200 and answer.upper().startswith("YES"), "The model knows the company rules", code, answer)
        print(f"      Question and rules together: {tokens} tokens")
        code, answer, _ = ask(region, OWN, ("user", "What is the colour of our team? Answer in one word."))
        check(code == 200 and "teal" in answer.lower(), "The app's own instructions still count", code, answer)
        code, answer, _ = ask(region, OWN, ("user", RULES))
        check(code == 200 and answer.upper().startswith("YES"), "The company rules too, when the app has its own", code, answer)
    sys.exit(failed)


main()
