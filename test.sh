#!/usr/bin/env bash
# Asks the AI Gateway a question, using a token from Entra ID.
#   bash test.sh "question"         through the load balancer
#   bash test.sh "question" east    one region only, east or west
# Needs CLIENT_SECRET, a client secret of the Entra app kong-api. It asks if that is not set.
set -euo pipefail

TENANT="d2b71c13-af02-4110-8fba-7459cec3dd52"
API_ID="f23750c7-ecd1-4ab7-b9cd-18b340dd67eb"
CLIENT_ID="${CLIENT_ID:-$API_ID}"
LOGIN="${LOGIN_URL:-https://login.microsoftonline.com}"

region="${2:-}"
[ -n "$region" ] || region='%header{x-region}'  # curl reads it from the response
case "${2:-}" in
  "") GATEWAY="${GATEWAY_URL:-http://localhost:8000}" ;;
  east) GATEWAY="http://localhost:8101" ;;
  west) GATEWAY="http://localhost:8102" ;;
  *) echo "The region must be east or west" >&2; exit 1 ;;
esac

question="${1:?Usage: bash test.sh \"your question\"}"
if [ -z "${CLIENT_SECRET:-}" ]; then
  read -rsp "Client secret (nothing shows as you paste): " CLIENT_SECRET
  echo
fi

# Secrets and tokens go through files, which keeps them out of the process list
answer="$(curl -sS "$LOGIN/$TENANT/oauth2/v2.0/token" \
  -d grant_type=client_credentials -d "client_id=$CLIENT_ID" -d "scope=api://$API_ID/.default" \
  --data-urlencode client_secret@<(printf %s "$CLIENT_SECRET"))"
token="$(python3 -c 'import json, sys
answer = json.load(sys.stdin)
if "access_token" not in answer:
    sys.exit("Entra ID refused: " + answer.get("error_description", str(answer)).splitlines()[0])
print(answer["access_token"])' <<< "$answer")"

python3 -c 'import json, sys; print(json.dumps({"model": "chat",
  "messages": [{"role": "user", "content": sys.argv[1]}]}))' "$question" |
  curl -sS --max-time 180 "$GATEWAY/v1/chat/completions" \
    -w "\nHTTP %{http_code}, region: $region\n" \
    -H "Content-Type: application/json" -H @<(echo "Authorization: Bearer $token") -d @-
