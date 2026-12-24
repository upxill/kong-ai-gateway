#!/usr/bin/env python3
"""Check that a model never sees emails and phone numbers, and that the app gets them back in the answer.

    python3 test-pii.py              both regions, with groq
    python3 test-pii.py gemini       another model
    python3 test-pii.py groq east    one region only: east or west
    python3 test-pii.py --down       after "docker compose stop pii": every question must be refused

It asks the model whether it can see a character that only the hidden value has.
Needs CLIENT_SECRET, a client secret of the Entra app kong-api. It asks if that is not set. Uses real tokens.
"""
import json
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

REGIONS = {"east": "http://localhost:8101", "west": "http://localhost:8102"}
EMAIL, PHONE = "anna@example.com", "212-555-0187"  # invented


def sees(character, text):
    return f'Does the text between the brackets contain the character "{character}"? Answer only YES or NO. [{text}]'


def main():
    options = sys.argv[1:]
    down = "--down" in options
    if down:
        options.remove("--down")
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
               "User-Agent": "test-pii/1.0"}
    failed = False

    def ask(region, *texts, **settings):
        """The messages alternate between the user and the model. Returns the HTTP code and the answer."""
        messages = [{"role": ("user", "assistant")[number % 2], "content": text} for number, text in enumerate(texts)]
        body = json.dumps({"model": model, "messages": messages, **settings}).encode()
        request = urllib.request.Request(f"{REGIONS[region]}/{model}/v1/chat/completions", body, headers)
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                text = response.read().decode(errors="replace")
                code = response.status
        except urllib.error.HTTPError as error:
            return error.code, error.read().decode(errors="replace")
        except OSError as error:
            sys.exit(f"Could not reach {region}: {error}")
        try:
            return code, json.loads(text)["choices"][0]["message"]["content"].strip()
        except (ValueError, KeyError, IndexError, AttributeError):
            return code, text

    def check(good, text, code, answer):
        nonlocal failed
        failed = failed or not good
        print(f"{'PASS' if good else 'FAIL'}  {text}" + ("" if good else f": HTTP {code} {answer[:300]}"))

    for region in regions:
        print(f"\n{region}, {model}")
        if down:
            code, answer = ask(region, "What is the capital of France? Answer in one word.")
            check(code >= 400, "Refuses questions while the container is down", code, answer)
            print(f"      The app sees: HTTP {code} {answer[:200].strip()}")
            continue
        for expected, text, question in (
            ("YES", "The model sees ordinary text", sees("@", "Meet me @ noon")),
            ("NO", "The model does not see an email", sees("@", f"Write to {EMAIL}")),
            ("YES", "The model sees an ordinary number", sees("8", "Room 8")),
            ("NO", "The model does not see a phone number", sees("8", f"Call {PHONE}")),
        ):
            code, answer = ask(region, question)
            check(code == 200 and answer.upper().startswith(expected), text, code, answer)

        code, answer = ask(region, "What is my email?", f"Your email is {EMAIL}.",
                           'Does your previous message contain the character "@"? Answer only YES or NO.')
        check(code == 200 and answer.upper().startswith("NO"), "The model does not see it in an earlier answer", code, answer)
        repeat = f"Repeat this sentence exactly, and nothing else: Write to {EMAIL} or call {PHONE}."
        code, answer = ask(region, repeat)
        check(code == 200 and EMAIL in answer and PHONE in answer, "The app gets the real values back", code, answer)
        code, answer = ask(region, repeat, stream=True)
        check(code == 200 and EMAIL in answer and PHONE in answer, "Also when the app asks for streaming", code, answer)
    sys.exit(failed)


main()
