#!/usr/bin/env bash
# Asks the AI Gateway a question, using a token from Entra ID.
#   bash tests/test.sh "question"              default model, through the load balancer
#   bash tests/test.sh "question" groq         choose the model: chat, or a name from models/, such as groq or groq-20b
#   bash tests/test.sh "question" groq east    one region only: east or west
# Needs CLIENT_SECRET, a client secret of the Entra app kong-api. It asks if that is not set.
set -euo pipefail

GATEWAY="${GATEWAY_URL:-http://localhost:8000}"

question="${1:?Usage: bash tests/test.sh \"your question\" [model] [region]}"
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

token="$(python3 "$(dirname "$0")/test-mcp.py" --token)" || exit 1

# The token goes through a file, which keeps it out of the process list
python3 -c 'import json, sys; print(json.dumps({"model": sys.argv[2],
  "messages": [{"role": "user", "content": sys.argv[1]}]}))' "$question" "$model" |
  curl -sS --max-time 180 "$url/chat/completions" \
    -w "\nHTTP %{http_code}, region: $region\n" \
    -H "Content-Type: application/json" -H @<(echo "Authorization: Bearer $token") -d @-
