#!/usr/bin/env python3
"""Fail if a key or private file is in the repository or the Terraform state."""
import json
import re
import subprocess
import sys
from pathlib import Path

STATES = sorted(Path("terraform").glob("**/*.tfstate"))
FORBIDDEN_FILES = re.compile(r"(^|/)\.env(\.|$)|\.(key|pem|p12|pfx|tfplan)$|\.postman_environment\.json$")
SECRETS = {
    "private key": re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    "Google API key": re.compile(r"\bAIza[\w-]{30,}|\bAQ\.[\w-]{30,}"),
    "Groq API key": re.compile(r"\bgsk_\w{20,}"),
    "NVIDIA API key": re.compile(r"\bnvapi-[\w-]{20,}"),
    "Datadog API key": re.compile(r"(?i)(dd|datadog)[-_]api[-_]key[\"'\s:=]+[0-9a-f]{32}\b"),
    "Konnect token": re.compile(r"\b(kpat|spat)_\w{20,}"),
}
SECRET_FIELDS = {"api_key", "client_secret", "personal_access_token", "service_account_json"}


def secret_fields(value, path=""):
    """Find filled-in secret fields and credentials that are not vault references."""
    if isinstance(value, dict):
        if str(value.get("name", "")).lower() in ("authorization", "x-goog-api-key", "api-key", "x-api-key"):
            if value.get("value") and not str(value["value"]).startswith("{vault://"):
                yield f"{path}.value"
        for key, item in value.items():
            if key in SECRET_FIELDS and item and not str(item).startswith("{vault://"):
                yield f"{path}.{key}"
            yield from secret_fields(item, f"{path}.{key}")
    elif isinstance(value, list):
        for index, item in enumerate(value):
            yield from secret_fields(item, f"{path}[{index}]")


problems = []
files = subprocess.run(["git", "ls-files", "-z"], check=True, capture_output=True, text=True).stdout.split("\0")
for name in filter(None, files):
    if FORBIDDEN_FILES.search(name):
        problems.append(f"{name} must not be in Git")
    text = Path(name).read_text(errors="ignore") if Path(name).is_file() else ""
    problems += [f"{name} contains a {kind}" for kind, pattern in SECRETS.items() if pattern.search(text)]
for state in STATES:
    for resource in json.loads(state.read_text()).get("resources", []):
        for instance in resource["instances"]:
            problems += [f"{state}: {resource['type']}.{resource['name']}{path} holds a secret"
                         for path in secret_fields(instance["attributes"])]
for problem in problems:
    print(f"::error::{problem}")
if problems:
    sys.exit(1)
print("No secrets found")
