#!/usr/bin/env bash
# Uses up the token limit of one model version in east only. West must then refuse it too, because both regions
# share one count, while another version still works.
#   bash tests/test-tokens.sh                    groq-20b, then groq-120b
#   bash tests/test-tokens.sh groq-120b gemini   other versions
# Needs CLIENT_SECRET, a client secret of kong-api. It asks if that is not set. Uses real tokens of the provider.
set -uo pipefail
cd "$(dirname "$0")" || exit 1

model="${1:-groq-20b}"
other="${2:-groq-120b}"
east="${EAST_URL:-http://localhost:8101}"
west="${WEST_URL:-http://localhost:8102}"
token="$(python3 test-mcp.py --token)" || exit 1
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failed=0

# ask MODEL ADDRESS: sets "code" and "tokens"
ask() {
  code="$(curl -sS --max-time 120 -o "$work/body" -w '%{http_code}' "$2/$1/v1/chat/completions" \
    -H @<(echo "Authorization: Bearer $token") -H "Content-Type: application/json" \
    -d "{\"model\": \"$1\", \"messages\": [{\"role\": \"user\", \"content\": \"Explain in 300 words how a load balancer works.\"}]}")"
  tokens="$(python3 -c 'import json, sys
try:
    print(json.load(open(sys.argv[1]))["usage"]["total_tokens"])
except Exception:
    print(0)' "$work/body")"
}

result() {
  if [ "$2" = "$3" ]; then echo "PASS  $1: HTTP $2"; else
    echo "FAIL  $1: expected HTTP $3, but got $2: $(head -c 300 "$work/body")"
    failed=1
  fi
}

echo "Using up the limit of $model, in east only"
used=0
for i in $(seq 1 20); do
  ask "$model" "$east"
  used=$((used + tokens))
  echo "  $i. HTTP $code, $tokens tokens, $used in total"
  [ "$code" = 200 ] || break
done

# The provider has limits of its own, with another message
result "East refuses $model" "$code" 429
grep -qi "rate limit exceeded" "$work/body" || { echo "FAIL  This answer is not from the gateway: $(head -c 300 "$work/body")"; failed=1; }
# The gateways exchange their counts every second
sleep 3
ask "$model" "$west"; result "West refuses it too, without having answered once" "$code" 429
ask "$other" "$east"; result "$other still works, it has its own limit" "$code" 200
[ "$failed" = 0 ] && echo "After a minute, $model works again"
exit "$failed"
