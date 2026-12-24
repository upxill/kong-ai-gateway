#!/usr/bin/env python3
"""Use an MCP server through the AI Gateway, as an AI app would.

    python3 tests/test-mcp.py everything                          list the tools you may use
    python3 tests/test-mcp.py everything echo message=hello       use a tool
    python3 tests/test-mcp.py everything echo message=hello east  one region only: east or west
    python3 tests/test-mcp.py --token                             only print a token, for tools such as VS Code

Needs CLIENT_SECRET, a client secret of the Entra app kong-api. It asks if that is not set.
"""
import getpass
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

SETTINGS = dict(re.findall(r"^(\w+): *(\S+)", (Path(__file__).resolve().parent.parent / "settings.yaml").read_text(), re.M))
TENANT, API_ID = SETTINGS["entra_tenant_id"], SETTINGS["entra_api_id"]
CLIENT_ID = os.environ.get("CLIENT_ID", API_ID)
LOGIN = os.environ.get("LOGIN_URL", "https://login.microsoftonline.com")
GATEWAYS = {None: os.environ.get("GATEWAY_URL", "http://localhost:8000"),
            "east": "http://localhost:8101", "west": "http://localhost:8102"}


def get_token():
    secret = os.environ.get("CLIENT_SECRET") or getpass.getpass("Client secret (nothing shows as you paste): ")
    form = urllib.parse.urlencode({"grant_type": "client_credentials", "client_id": CLIENT_ID,
                                   "client_secret": secret, "scope": f"api://{API_ID}/.default"})
    # The form goes in through stdin, which keeps the secret out of the process list
    result = subprocess.run(["curl", "-sS", "-d", "@-", f"{LOGIN}/{TENANT}/oauth2/v2.0/token"],
                            input=form, text=True, capture_output=True)
    try:
        answer = json.loads(result.stdout)
    except ValueError:
        sys.exit(f"Could not reach Entra ID: {result.stderr.strip()}")
    if "access_token" not in answer:
        sys.exit(f"Entra ID refused: {answer.get('error_description', answer)}".splitlines()[0])
    return answer["access_token"]


class Session:
    def __init__(self, url, token):
        self.url, self.number = url, 0
        self.headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json",
                        "Accept": "application/json, text/event-stream"}

    def send(self, method, params=None, expect_answer=True):
        message = {"jsonrpc": "2.0", "method": method, "params": params or {}}
        if expect_answer:
            self.number += 1
            message["id"] = self.number
        request = urllib.request.Request(self.url, json.dumps(message).encode(), self.headers)
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                if response.headers.get("mcp-session-id"):
                    self.headers["Mcp-Session-Id"] = response.headers["mcp-session-id"]
                return self.read_answer(response) if expect_answer else None
        except urllib.error.HTTPError as error:
            sys.exit(f"{method}: HTTP {error.code} {error.read().decode(errors='replace')[:300]}")
        except urllib.error.URLError as error:
            sys.exit(f"Could not reach {self.url}: {error.reason}")

    def read_answer(self, response):
        """The answer is plain JSON, or one of the events in a stream."""
        if "text/event-stream" not in response.headers.get("content-type", ""):
            return json.loads(response.read() or b"{}")
        for line in response:
            if line.startswith(b"data:"):
                event = json.loads(line[5:] or b"{}")
                if event.get("id") == self.number:
                    return event
        sys.exit("The server closed the stream without an answer")


def main():
    options = sys.argv[1:]
    region = options.pop() if options and options[-1] in ("east", "west") else None
    if not options:
        sys.exit(__doc__.strip())
    if options == ["--token"]:
        print(get_token())
        return
    server, *rest = options
    session = Session(f"{GATEWAYS[region]}/mcp/{server}", get_token())
    started = session.send("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                          "clientInfo": {"name": "test-mcp", "version": "1.0"}})
    if "error" in started:
        sys.exit(f"initialize: {started['error']}")
    session.headers["MCP-Protocol-Version"] = started["result"]["protocolVersion"]
    session.send("notifications/initialized", expect_answer=False)

    if not rest:
        tools = session.send("tools/list").get("result", {}).get("tools", [])
        print(f"{len(tools)} tool(s) you may use at /mcp/{server}")
        for tool in tools:
            print(f"  {tool['name']}: {' '.join((tool.get('description') or '').split())[:90]}")
        return
    tool, *pairs = rest
    arguments = {}
    for pair in pairs:
        name, _, value = pair.partition("=")
        try:
            arguments[name] = json.loads(value)  # numbers and true or false
        except ValueError:
            arguments[name] = value
    answer = session.send("tools/call", {"name": tool, "arguments": arguments})
    if "error" in answer:
        sys.exit(f"Refused: {answer['error'].get('message')}")
    for part in answer["result"].get("content", []):
        print(part.get("text", f"[{part.get('type')}]")[:1500])


main()
