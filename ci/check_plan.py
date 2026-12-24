#!/usr/bin/env python3
"""Check what a region would look like after a plan. Reads "terraform show -json" from stdin.

Prints one line per check, starting with PASS or FAIL. Any FAIL means the plan cannot be approved.
To allow a new provider or a higher limit, change the rules here in the same pull request.
"""
import json
import re
import sys
from pathlib import Path
from urllib.parse import urlsplit

sys.dont_write_bytecode = True
from guardrail_examples import ALLOWED, BLOCKED  # noqa: E402

SETTINGS = dict(re.findall(r"^(\w+): *(\S+)", (Path(__file__).resolve().parent.parent / "settings.yaml").read_text(), re.M))
MAX_TOKENS = 4096
ISSUER = f"https://login.microsoftonline.com/{SETTINGS['entra_tenant_id']}/v2.0"
ALLOWED_HOSTS = {"api.groq.com": "Groq", "integrate.api.nvidia.com": "NVIDIA"}
MODELS_ONLY = '!http.path.startsWith("/mcp/") && !http.path.startsWith("/agents/")'  # not models
LOG_TYPES = {"http-log", "file-log", "tcp-log", "udp-log", "syslog", "loggly", "kafka-log", "opentelemetry", "zipkin"}
PRIVATE_FIELDS = {"client_ip", "request.headers", "request.querystring", "response.headers", "ai.proxy.payload"}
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


resources = json.load(sys.stdin).get("planned_values", {}).get("root_module", {}).get("resources", [])


def of_type(name):
    return [item["values"] for item in resources if item["type"] == f"konnect_ai_gateway_{name}"]


models = [item.get("model") or item.get("api") or {} for item in of_type("model")]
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



def removes_token(policy):
    headers = (json.loads(policy.get("config") or "{}").get("remove") or {}).get("headers")
    return policy.get("enabled") is not False and not policy.get("condition") and "authorization" in str(headers).lower()


# One policy covers everything. An entity with a policy of the same type uses that one instead.
transformers = {policy.get("name"): policy for policy in of_type("policy") if policy.get("type") == "request-transformer"}
everywhere = any(policy.get("global") and removes_token(policy) for policy in transformers.values())
servers = [item.get("passthrough_listener") or {} for item in of_type("mcp_server")]
agents = of_type("agent")
groups = {item.get("name") for item in of_type("consumer_group")}
mcp_problems = []
token_problems = []
for item in models + servers + agents:
    own = [transformers[name] for name in item.get("policies") or [] if name in transformers]
    if not (all(removes_token(policy) for policy in own) if own else everywhere):
        token_problems.append(f"{item.get('name')} passes the caller's token on")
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
            and config.get("strategy") == "redis" and 1 <= (config.get("sync_rate") or 0) <= 5
            and all(rule.get("limits") and any(match.get("type") == "consumer" and match.get("key") == "custom_id" and match.get("partition_by")
                                                for match in rule.get("match") or [])
                    for rule in config.get("policies") or [{}])):
        token_limits.add(policy.get("name"))
budget_problems = [f"Model {model.get('name')} has no token limit for each app" for model in models
                   if not token_limits & set(model.get("policies") or [])]

# The guardrail covers everything. An entity with a policy of the same type would use that one instead.
guards = [policy for policy in of_type("policy") if policy.get("type") == "ai-prompt-guard"]
guard_problems = []
if len(guards) != 1:
    guard_problems.append(f"There must be exactly one guardrail for all models, not {len(guards)}")
for guard in guards:
    config = json.loads(guard.get("config") or "{}")
    user = (config.get("message_selection") or {}).get("user")  # any setting in it reads less than everything
    for wrong, text in (
        (not guard.get("global"), "does not cover every model"),
        (guard.get("enabled") is False, "is switched off"),
        (guard.get("condition") not in (None, "", MODELS_ONLY), "skips more than MCP servers and agents"),
        (bool(config.get("continue_on_detection")), "only reports, and does not block"),
        (user is None or any(user.values()), "does not check everything users write"),
        (bool(config.get("log_blocked_content")), "writes blocked secrets to the log"),
    ):
        if wrong:
            guard_problems.append(f"The guardrail {text}")
    patterns = []
    for pattern in config.get("deny_patterns") or []:
        try:
            patterns.append(re.compile(pattern))
        except re.error as error:
            guard_problems.append(f"The guardrail has a pattern with a mistake: {error}, in {pattern[:80]}")
    if len(patterns) > 10 or any(len(pattern.pattern) > 500 for pattern in patterns):
        guard_problems.append("The guardrail has more than Kong takes: 10 patterns of 500 characters")
    for name, text in BLOCKED.items():
        if not any(pattern.search(text) for pattern in patterns):
            guard_problems.append(f"The guardrail does not block {name}")
    for name, text in ALLOWED.items():
        if any(pattern.search(text) for pattern in patterns):
            guard_problems.append(f"The guardrail blocks {name}")

# The same for hiding personal data
hiders = [policy for policy in of_type("policy") if policy.get("type") == "ai-sanitizer"]
hide_problems = []
if len(hiders) != 1:
    hide_problems.append(f"There must be exactly one policy that hides personal data, not {len(hiders)}")
for hider in hiders:
    config = json.loads(hider.get("config") or "{}")
    selection = config.get("message_selection") or {}
    for wrong, text in (
        (not hider.get("global"), "does not cover every model"),
        (hider.get("enabled") is False, "is switched off"),
        (hider.get("condition") not in (None, "", MODELS_ONLY), "skips more than MCP servers and agents"),
        (not {"email", "phone"} <= set(config.get("anonymize") or []), "must hide emails and phone numbers"),
        (config.get("host") != "pii", "sends questions to an unknown service"),
        (config.get("stop_on_error") is not True, "lets questions through when its service is down"),
        (config.get("skip_logging_sanitized_items") is not True, "writes personal data to the log"),
        (any(selection.get(kind) is None or any(selection[kind].values()) for kind in ("user", "assistant", "tool_result")),
         "does not read the whole conversation"),
        (config.get("sanitization_mode") == "OUTPUT", "only covers answers"),
    ):
        if wrong:
            hide_problems.append(f"The policy for personal data {text}")

# The same for the company rules
rules = [policy for policy in of_type("policy") if policy.get("type") == "ai-prompt-decorator"]
rule_problems = []
if len(rules) != 1:
    rule_problems.append(f"There must be exactly one policy with company rules, not {len(rules)}")
for rule in rules:
    prompts = json.loads(rule.get("config") or "{}").get("prompts") or {}
    text = "\n".join(message.get("content") or "" for message in prompts.get("prepend") or [])
    for wrong, problem in (
        (not rule.get("global"), "do not reach every model"),
        (rule.get("enabled") is False, "are switched off"),
        (rule.get("condition") not in (None, "", MODELS_ONLY), "skip more than MCP servers and agents"),
        ([message.get("role") for message in prompts.get("prepend") or []] != ["system"], "must be one system message"),
        (bool(prompts.get("append")), "must not change what the user asks"),
        ("PLACEHOLDER0" not in text, "must tell the model to keep placeholders"),
    ):
        if wrong:
            rule_problems.append(f"The company rules {problem}")

# Logs leave the gateway, so they may go to Datadog only, and must not hold keys or what people write
log_problems = []
loggers = [policy for policy in of_type("policy") if policy.get("type") in LOG_TYPES]
for logger in loggers:
    config = json.loads(logger.get("config") or "{}")
    removed = {field for field, code in (config.get("custom_fields_by_lua") or {}).items() if code == "return nil"}
    url = urlsplit(config.get("http_endpoint") or "")
    host = url.hostname or ""
    for wrong, text in (
        (logger.get("type") != "http-log", "is of a type that these rules do not cover"),
        (url.scheme != "https" or not (host.startswith("http-intake.logs.") and host.endswith((".datadoghq.com", ".datadoghq.eu"))),
         "sends logs to an unknown address"),
        (any(not str(value).startswith("{vault://") for value in (config.get("headers") or {"": ""}).values()), "has its key in the plan"),
        (not PRIVATE_FIELDS <= removed, f"must leave out {', '.join(sorted(PRIVATE_FIELDS - removed))}"),
    ):
        if wrong:
            log_problems.append(f"The policy {logger.get('name')} {text}")
for model in models:
    if ((model.get("config") or {}).get("logging") or {}).get("payloads"):
        log_problems.append(f"Model {model.get('name')} logs what apps send")

if not models:
    print("FAIL  The plan leaves no models")
report(login_problems, "Every model requires an Entra ID login, and all but the default name the apps that may use them")
report(limit_problems, f"Every model is limited to {MAX_TOKENS} tokens or less per answer")
report(budget_problems, "Every model limits the tokens a minute of each app, counted for both regions together")
report(guard_problems, "Every question to a model is checked for secrets, card numbers and known attacks")
report(hide_problems, "Emails and phone numbers are hidden from every model, and never logged")
report(rule_problems, "Every model gets the company rules")
report(log_problems, "Logs hold no questions, answers, keys or addresses of people")
report(provider_problems, f"Only allowed providers: {', '.join([*ALLOWED_BUILT_IN.values(), *ALLOWED_HOSTS.values()])}")
report(key_problems, "Every provider has a key, and only as a reference")
report(token_problems, "Callers' tokens stay inside the gateway")
if servers:
    report(mcp_problems, f"All {len(servers)} MCP servers need a login, block unlisted tools, and have a limit and a log")
if agents:
    report(agent_problems, f"All {len(agents)} agents need a login, name the apps that may use them, use HTTPS and have a limit")
