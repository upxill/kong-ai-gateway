#!/usr/bin/env bash
# Asks the AI Gateway a question, using a token from Entra ID.
#   bash test.sh "question"              default model, through the load balancer
#   bash test.sh "question" groq         choose the model: chat, or a name from models/, such as groq or groq-20b
#   bash test.sh "question" groq east    one region only: east or west
# Needs CLIENT_SECRET, a client secret of the Entra app kong-api. It asks if that is not set.
set -euo pipefail

TENANT="d2b71c13-af02-4110-8fba-7459cec3dd52"
API_ID="f23750c7-ecd1-4ab7-b9cd-18b340dd67eb"
CLIENT_ID="${CLIENT_ID:-$API_ID}"
LOGIN="${LOGIN_URL:-https://login.microsoftonline.com}"
GATEWAY="${GATEWAY_URL:-http://localhost:8000}"

question="${1:?Usage: bash test.sh \"your question\" [model] [region]}"
model=chat
region='%header{x-region}'  # curl reads it from the response
for option in "${@:2}"; do
  case "$option" in
    east) region=east; GATEWAY="http://localhost:8101" ;;
    west) region=west; GATEWAY="http://localhost:8102" ;;
    *) model="$option" ;;
  esac
done
# Each model has its own address. "chat" is the default one.
[ "$model" = chat ] && url="$GATEWAY/v1" || url="$GATEWAY/$model/v1"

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

python3 -c 'import json, sys; print(json.dumps({"model": sys.argv[2],
  "messages": [{"role": "user", "content": sys.argv[1]}]}))' "$question" "$model" |
  curl -sS --max-time 180 "$url/chat/completions" \
    -w "\nHTTP %{http_code}, region: $region\n" \
    -H "Content-Type: application/json" -H @<(echo "Authorization: Bearer $token") -d @-
