#!/usr/bin/env python3
"""Use an A2A agent through the AI Gateway, as another app or agent would.

    python3 tests/test-agent.py ny-law                     show the agent's card
    python3 tests/test-agent.py ny-law "your question"     send it a task
    python3 tests/test-agent.py ny-law "question" east     one region only: east or west

Needs CLIENT_SECRET, like tests/test-mcp.py. It asks if that is not set.
"""
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path
from urllib.parse import urlsplit

GATEWAYS = {None: os.environ.get("GATEWAY_URL", "http://localhost:8000"),
            "east": "http://localhost:8101", "west": "http://localhost:8102"}
UNFINISHED = {"submitted", "working"}


def get_token():
    helper = Path(__file__).with_name("test-mcp.py")
    result = subprocess.run([sys.executable, str(helper), "--token"], stdout=subprocess.PIPE, text=True)
    if result.returncode:
        sys.exit(1)
    return result.stdout.strip()


class Agent:
    """Only ever calls the gateway. Addresses in the card are used for their path, so the token goes nowhere else."""

    def __init__(self, base, token):
        self.base, self.token, self.version, self.url = base, token, "0.3", base

    def request(self, url, body=None):
        headers = {"Authorization": f"Bearer {self.token}", "Accept": "application/json",
                   "User-Agent": "kong-ai-gateway-test-agent/1.0"}
        if body:
            headers |= {"Content-Type": "application/json", "A2A-Version": self.version}
        request = urllib.request.Request(url, json.dumps(body).encode() if body else None, headers)
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                return json.load(response)
        except urllib.error.HTTPError as error:
            sys.exit(f"HTTP {error.code} {error.read().decode(errors='replace')[:300]}")
        except urllib.error.URLError as error:
            sys.exit(f"Could not reach {url}: {error.reason}")
        except ValueError:
            sys.exit(f"{url} did not answer with JSON")

    def read_card(self):
        card = self.request(f"{self.base}/.well-known/agent-card.json")
        interfaces = [item for item in card.get("supportedInterfaces") or []
                      if (item.get("protocolBinding") or "JSONRPC").upper() == "JSONRPC"]
        interfaces.append({"url": card.get("url") or "", "protocolVersion": card.get("protocolVersion") or "0.3"})
        newest = next((item for item in interfaces if str(item.get("protocolVersion")).startswith("1")), interfaces[0])
        self.version = "1.0" if str(newest.get("protocolVersion")).startswith("1") else "0.3"
        address = urlsplit(newest.get("url") or card.get("url") or "")
        root = urlsplit(self.base).path
        path = address.path.rstrip("/")
        self.url = self.base + (path[len(root):] if path.startswith(root) else path)
        return card, address.geturl()

    def call(self, new_name, old_name, params):
        name = new_name if self.version == "1.0" else old_name
        answer = self.request(self.url, {"jsonrpc": "2.0", "id": str(uuid.uuid4()), "method": name, "params": params})
        if "error" in answer:
            sys.exit(f"The agent refused: {answer['error'].get('message')}")
        return answer.get("result") or {}

    def send(self, text):
        if self.version == "1.0":
            message = {"messageId": str(uuid.uuid4()), "role": "ROLE_USER", "parts": [{"text": text}]}
        else:
            message = {"kind": "message", "messageId": str(uuid.uuid4()), "role": "user",
                       "parts": [{"kind": "text", "text": text}]}
        result = self.call("SendMessage", "message/send", {"message": message})
        result = result.get("task") or result.get("message") or result
        # A longer task goes on after the first answer, so ask again until it is done
        for _ in range(30):
            if state(result) not in UNFINISHED or not result.get("id"):
                break
            time.sleep(2)
            result = self.call("GetTask", "tasks/get", {"id": result["id"]})
            result = result.get("task") or result
        return result


def state(result):
    value = (result.get("status") or {}).get("state") or "completed"
    return value.lower().removeprefix("task_state_")


def texts(value):
    """Every text in an answer, except the history, which repeats the question."""
    if isinstance(value, dict):
        if isinstance(value.get("text"), str):
            yield value["text"]
        for key, item in value.items():
            if key != "history":
                yield from texts(item)
    elif isinstance(value, list):
        for item in value:
            yield from texts(item)


def main():
    options = sys.argv[1:]
    region = options.pop() if len(options) > 1 and options[-1] in ("east", "west") else None
    if not options or len(options) > 2:
        sys.exit(__doc__.strip())
    base = f"{GATEWAYS[region]}/agents/{options[0]}"
    agent = Agent(base, get_token())
    card, advertised = agent.read_card()
    if len(options) == 1:
        print(f"{card.get('name')}: {(card.get('description') or '')[:200]}")
        print(f"A2A version: {agent.version}")
        own = [f"{gateway}/agents/{options[0]}" for gateway in GATEWAYS.values()]
        through = any(advertised == address or advertised.startswith(address + "/") for address in own)
        print(f"Address in the card: {advertised} ({'through' if through else 'NOT through'} the gateway)")
        for skill in card.get("skills") or []:
            print(f"  {skill.get('id')}: {(skill.get('description') or '')[:100]}")
        return
    result = agent.send(options[1])
    print("\n".join(dict.fromkeys(texts(result)))[:3000] or "The agent sent no text")
    print(f"State: {state(result)}")


main()
