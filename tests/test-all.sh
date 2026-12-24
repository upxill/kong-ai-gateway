#!/usr/bin/env bash
# Runs every test and shows one line for each. Takes about 5 minutes, and uses a few real tokens.
#   bash tests/test-all.sh          both regions
#   bash tests/test-all.sh west     one region only: east or west
# It asks once for a client secret of kong-api. The one of reports-app is optional: press Enter to skip its test.
set -uo pipefail
cd "$(dirname "$0")" || exit 1

case "${1:-both}" in
  both) regions="east west"; one="" ;;
  east|west) regions="$1"; one="$1" ;;
  *) echo "Usage: bash tests/test-all.sh [east|west]" >&2; exit 1 ;;
esac

if [ -z "${CLIENT_SECRET:-}" ]; then
  read -rsp "Client secret of kong-api (nothing shows as you paste): " CLIENT_SECRET
  echo
fi
export CLIENT_SECRET
if [ -z "${REPORTS_SECRET:-}" ]; then
  read -rsp "Client secret of reports-app, or Enter to skip: " REPORTS_SECRET
  echo
fi
export -n REPORTS_SECRET # only its own test gets it

log="$(mktemp)"
trap 'rm -f "$log"' EXIT
passed=0
failed=0
skipped=0

line() { printf '%-5s %-58s %s\n' "$1" "$2" "$3"; }

# run NAME EXPECTED COMMAND: passes if the output contains the expected text.
# With "-" as the expected text, the command itself must succeed and print no FAIL.
run() {
  local name="$1" expected="$2" started=$SECONDS code=0 good=no
  shift 2
  [ ! -t 1 ] || printf '...   %s\r' "$name" # what it is doing now
  "$@" > "$log" 2>&1 < /dev/null || code=$?
  if [ "$expected" = - ]; then
    if [ "$code" = 0 ] && ! grep -q '^FAIL' "$log"; then good=yes; fi
  elif grep -qF -- "$expected" "$log"; then
    good=yes
  fi
  if [ "$good" = yes ]; then
    passed=$((passed + 1))
    line PASS "$name" "$((SECONDS - started))s"
  else
    failed=$((failed + 1))
    line FAIL "$name" "$((SECONDS - started))s"
    # Only what helps: the failed lines, or the end of the output
    { grep '^FAIL' "$log" || tail -n 4 "$log"; } | cut -c1-300 | sed 's/^/        /'
  fi
}

containers() {
  local name missing=0
  if [ "${RUNS_IN:-docker}" = aks ]; then
    kubectl --namespace ai-gateway wait --for=condition=Available deployment --all --timeout=60s
    return
  fi
  for name in ai-east ai-west ai-lb ai-redis ai-pii mcp-everything; do
    if [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" != true ]; then
      echo "FAIL  $name is not running. Start it with: docker compose up -d"
      missing=1
    fi
  done
  return "$missing"
}

no_token() {
  curl -s -o /dev/null -w 'HTTP %{http_code}\n' "http://localhost:$1/v1/chat/completions" \
    -H 'Content-Type: application/json' -d '{"model": "chat", "messages": [{"role": "user", "content": "Hello"}]}'
}

access() { bash test-access.sh "$1" <<< "$REPORTS_SECRET"; }

echo "Testing $regions, version $(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
echo
run "All containers are running" - containers
if [ "$failed" -gt 0 ]; then
  echo "The other tests need them, so nothing else was tested."
  exit 1
fi

for region in $regions; do
  port=8101
  [ "$region" = east ] || port=8102
  run "$region: refuses a call without a token" "HTTP 401" no_token "$port"
  run "$region: a model answers" "HTTP 200" bash test.sh "Say hello" groq "$region"
  run "$region: an MCP tool works" "Echo: hello" python3 test-mcp.py everything echo message=hello "$region"
  run "$region: a tool that is not listed is blocked" "HTTP 403" python3 test-mcp.py everything get-sum a=2 b=3 "$region"
done
run "An agent finishes a task" "State: completed" \
  python3 test-agent.py ny-law "What is the statute of limitations for breach of contract in New York?" ${one:+"$one"}

if [ -z "$one" ]; then
  run "Both regions share one token limit" - bash test-tokens.sh
else
  line SKIP "Both regions share one token limit" "needs both regions"
  skipped=$((skipped + 1))
fi
run "Secrets and known attacks are blocked" - python3 test-guardrails.py groq ${one:+"$one"}
run "Models do not see emails and phone numbers" - python3 test-pii.py groq ${one:+"$one"}
run "Models get the company rules" - python3 test-rules.py groq ${one:+"$one"}
run "The caller's token never leaves the gateway" - bash test-token-removal.sh ${one:+"$one"}

if [ -n "$REPORTS_SECRET" ]; then
  for region in $regions; do run "$region: an app without access is kept out" - access "$region"; done
else
  line SKIP "An app without access is kept out" "no secret for reports-app"
  skipped=$((skipped + 1))
fi

echo
echo "$passed passed, $failed failed, $skipped skipped, in $((SECONDS / 60)) min $((SECONDS % 60)) s"
[ "$failed" = 0 ]
