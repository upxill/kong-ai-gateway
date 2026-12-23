#!/usr/bin/env python3
"""Check what a region would look like after a plan. Reads "terraform show -json" from stdin.

Prints one line per check, starting with PASS or FAIL. Any FAIL means the plan cannot be approved.
To allow a new provider or a higher limit, change the rules here in the same pull request.
"""
import json
import sys
from urllib.parse import urlsplit

MAX_TOKENS = 4096
ISSUER = "https://login.microsoftonline.com/d2b71c13-af02-4110-8fba-7459cec3dd52/v2.0"
ALLOWED_HOSTS = {"api.groq.com": "Groq", "integrate.api.nvidia.com": "NVIDIA"}
OPEN_MODELS = {"chat"}  # every registered app may use these
ALLOWED_BUILT_IN = {"gemini": "Google"}  # providers whose address Kong knows itself


def filled(union):
    """Terraform lists every possible type. Return the one that is used, as (type, value)."""
    return next(((kind, value) for kind, value in (union or {}).items() if value and isinstance(value, dict)), (None, {}))


def report(problems, passed):
    if problems:
        for problem in sorted(set(problems)):
            print(f"FAIL  {problem}")
    else:
        print(f"PASS  {passed}")


plan = json.load(sys.stdin)
resources = plan.get("planned_values", {}).get("root_module", {}).get("resources", [])


def of_type(name):
    return [item["values"] for item in resources if item["type"] == f"konnect_ai_gateway_{name}"]


models = [item.get("model") or item.get("api") or {} for item in of_type("model")]

# With a new policy, the order of an entity's policies is only known after applying. Then accept those that the
# Terraform code can give it: the token policy, and one of the limits.
ORDER_UNKNOWN = {"model": "token_limit", "agent": "agent_limit"}


def fill_policies(entities, kind):
    named = [item["values"].get("name") for item in resources if item["type"] == "konnect_ai_gateway_policy"
             and item["name"] in ("remove_caller_token", ORDER_UNKNOWN[kind])]
    code = str([item.get("expressions") for item in plan.get("configuration", {}).get("root_module", {}).get("resources", [])
                if item["type"] == f"konnect_ai_gateway_{kind}"])
    known = "local.model_policies" in code if kind == "model" else "konnect_ai_gateway_policy.remove_caller_token" in code
    for entity in entities:
        if None in (entity.get("policies") or [None]) and known:
            entity["policies"] = named


logins = {}
login_problems, limit_problems, provider_problems, key_problems = [], [], [], []

for strategy in of_type("auth_strategy"):
    entra = strategy.get("openid_connect")
    if not entra:
        login_problems.append(f"Login {(strategy.get('key_auth') or {}).get('name', '?')} is not Entra ID")
        continue
    config = entra.get("config") or {}
    logins[entra.get("name")] = True
    for wrong, text in (
        (config.get("issuer") != ISSUER, "accepts tokens from another issuer"),
        (not config.get("audience_required"), "accepts tokens meant for other APIs"),
        (config.get("auth_methods") != ["bearer"], "allows more than bearer tokens"),
        (config.get("consumer_optional") is not False, "lets in apps that are not registered"),
        (bool(config.get("anonymous")), "lets in callers without a token"),
        (bool(config.get("ignore_signature")), "does not check token signatures"),
    ):
        if wrong:
            login_problems.append(f"Login {entra.get('name')} {text}")

app_groups = {item.get("name") for item in of_type("consumer_group") if str(item.get("name")).startswith("app-")}
for model in models:
    name = model.get("name", "?")
    used = (model.get("access") or {}).get("auth_strategies") or []
    if not used:
        login_problems.append(f"Model {name} needs no login")
    login_problems += [f"Model {name} uses unknown login {login}" for login in used if login not in logins]
    allowed = ((model.get("access") or {}).get("acls") or {}).get("allow") or []
    if name not in OPEN_MODELS and not (allowed and set(allowed) <= app_groups):
        login_problems.append(f"Model {name} does not say which apps may use it")
    if not model.get("targets"):
        provider_problems.append(f"Model {name} has no provider")
    for target in model.get("targets") or []:
        kind, config = filled(target.get("config"))
        limit = config.get("max_tokens")
        if not limit:
            limit_problems.append(f"Model {name} has no max_tokens")
        elif limit > MAX_TOKENS:
            limit_problems.append(f"Model {name} allows {limit} tokens. The limit is {MAX_TOKENS}")
        address = config.get("upstream_url") or config.get("upstream_base_url")
        if address:
            url = urlsplit(address)
            if url.scheme != "https" or url.hostname not in ALLOWED_HOSTS:
                provider_problems.append(f"Model {name} calls {url.scheme}://{url.hostname}, which is not allowed")
        elif kind not in ALLOWED_BUILT_IN:
            provider_problems.append(f"Model {name} uses provider type {kind}, which is not allowed")

for provider in of_type("model_provider"):
    _, details = filled(provider)
    auth = (details.get("config") or {}).get("auth") or {}
    auth = auth.get("basic") or auth  # some provider types have an extra level
    values = [str(item.get("value") or "") for item in (auth.get("headers") or []) + (auth.get("params") or [])]
    if not any(values):
        key_problems.append(f"Provider {details.get('name')} has no key")
    if any(value and not value.startswith("{vault://") for value in values):
        key_problems.append(f"Provider {details.get('name')} has its key in the plan")

token_policies = {
    policy.get("name") for policy in of_type("policy")
    if policy.get("type") == "request-transformer" and policy.get("enabled") is not False
    and "authorization" in str((json.loads(policy.get("config") or "{}").get("remove") or {}).get("headers")).lower()
}
servers = [item.get("passthrough_listener") or {} for item in of_type("mcp_server")]
agents = of_type("agent")
fill_policies(models, "model")
fill_policies(agents, "agent")
groups = {item.get("name") for item in of_type("consumer_group")}
mcp_problems = []
token_problems = [
    f"{item.get('name')} passes the caller's token on" for item in models + servers + agents
    if not token_policies & set(item.get("policies") or [])
]
for server in servers:
    name = server.get("name", "of another type, which these rules do not cover")
    access = (server.get("access") or {}).get("consumer") or {}
    used = access.get("auth_strategies") or []
    if not used or any(login not in logins for login in used):
        mcp_problems.append(f"MCP server {name} needs no Entra ID login")
    if (access.get("default_tool_acls") or {}).get("allow") != ["nobody"] or "nobody" not in groups:
        mcp_problems.append(f"MCP server {name} does not block tools that are not listed")
    for tool in server.get("tools") or []:
        if not (((tool.get("access") or {}).get("acls") or {}).get("allow")):
            mcp_problems.append(f"MCP server {name} lets every app use {tool.get('name')}")
    if not (server.get("rate_limiting") or {}).get("limits"):
        mcp_problems.append(f"MCP server {name} has no limit")
    logging = (server.get("config") or {}).get("logging") or {}
    if not logging.get("audits") or logging.get("payloads"):
        mcp_problems.append(f"MCP server {name} must log who uses a tool, but not what they send")

limits = {policy.get("name") for policy in of_type("policy")
          if policy.get("type") == "rate-limiting" and policy.get("enabled") is not False
          and json.loads(policy.get("config") or "{}").get("minute")}
agent_problems = []
for agent in agents:
    name = agent.get("name")
    access = agent.get("access") or {}
    used = access.get("auth_strategies") or []
    if not used or any(login not in logins for login in used):
        agent_problems.append(f"Agent {name} needs no Entra ID login")
    allowed = (access.get("acls") or {}).get("allow") or []
    if not allowed or not set(allowed) <= app_groups:
        agent_problems.append(f"Agent {name} does not say which apps may use it")
    if not str((agent.get("config") or {}).get("url")).startswith("https://"):
        agent_problems.append(f"Agent {name} is not reached over HTTPS")
    if not limits & set(agent.get("policies") or []):
        agent_problems.append(f"Agent {name} has no limit")
    if ((agent.get("config") or {}).get("logging") or {}).get("payloads"):
        agent_problems.append(f"Agent {name} logs what apps send")

token_limits = set()
for policy in of_type("policy"):
    config = json.loads(policy.get("config") or "{}")
    if (policy.get("type") == "ai-rate-limiting-advanced" and policy.get("enabled") is not False
            and config.get("strategy") == "redis"
            and all(rule.get("limits") and any(match.get("type") == "consumer" and match.get("partition_by")
                                                for match in rule.get("match") or [])
                    for rule in config.get("policies") or [{}])):
        token_limits.add(policy.get("name"))
budget_problems = [f"Model {model.get('name')} has no token limit for each app" for model in models
                   if not token_limits & set(model.get("policies") or [])]

if not models:
    print("FAIL  The plan leaves no models")
report(login_problems, "Every model requires an Entra ID login, and all but the default name the apps that may use them")
report(limit_problems, f"Every model is limited to {MAX_TOKENS} tokens or less per answer")
report(budget_problems, "Every model limits the tokens a minute of each app, counted for both regions together")
report(provider_problems, f"Only allowed providers: {', '.join([*ALLOWED_BUILT_IN.values(), *ALLOWED_HOSTS.values()])}")
report(key_problems, "Every provider has a key, and only as a reference")
report(token_problems, "Callers' tokens stay inside the gateway")
if servers:
    report(mcp_problems, f"All {len(servers)} MCP servers need a login, block unlisted tools, and have a limit and a log")
if agents:
    report(agent_problems, f"All {len(agents)} agents need a login, name the apps that may use them, use HTTPS and have a limit")
