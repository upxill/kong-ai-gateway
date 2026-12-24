#!/usr/bin/env bash
# Checks that the gateway removes the caller's token before a request reaches a server. It listens at the MCP test
# server, and prints only how many requests carried a token, never the token itself.
#   bash tests/test-token-removal.sh          through the load balancer
#   bash tests/test-token-removal.sh west     one region only: east or west
# Needs CLIENT_SECRET, a client secret of kong-api. It asks if that is not set.
set -uo pipefail
cd "$(dirname "$0")" || exit 1

if [ -z "${CLIENT_SECRET:-}" ]; then
  read -rsp "Client secret of kong-api (nothing shows as you paste): " CLIENT_SECRET
  echo
fi
export CLIENT_SECRET
capture="$(mktemp)"
trap 'rm -f "$capture"' EXIT

# "bash aks.sh test" sets RUNS_IN, because there the server runs in Azure
server=(docker exec mcp-everything)
[ "${RUNS_IN:-docker}" != aks ] || server=(kubectl --namespace ai-gateway exec deployment/mcp-everything --)

"${server[@]}" sh -c \
  'apk add -q tcpdump && timeout 15 tcpdump -i any -A -s0 -l "tcp dst port 3001" 2>/dev/null' > "$capture" &
sleep 6
python3 test-mcp.py everything echo message=hello "$@"
wait
requests="$(grep -ac 'POST /mcp' "$capture")"
tokens="$(grep -aic '^authorization:' "$capture")"
echo "Requests: $requests, with a token: $tokens"
if [ "$requests" -gt 0 ] && [ "$tokens" = 0 ]; then
  echo "PASS  The server never saw the caller's token"
else
  echo "FAIL  Expected at least one request, and none with a token"
  exit 1
fi
