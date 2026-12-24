#!/usr/bin/env bash
# Checks that an app without access is kept out. Uses reports-app, which has a file in apps/, but is named in no other.
#   bash tests/test-access.sh          east
#   bash tests/test-access.sh west     west
# Asks for a client secret of reports-app, not of kong-api.
set -uo pipefail
cd "$(dirname "$0")" || exit 1

CLIENT_ID="$(sed -n 's/^client_id: *//p' ../apps/reports-app.yaml)"
export CLIENT_ID
region="${1:-east}"
read -rsp "Client secret of reports-app (nothing shows as you paste): " CLIENT_SECRET
echo
export CLIENT_SECRET
failed=0

# check NAME EXPECTED COMMAND: the output of the command must contain the expected text
check() {
  local name="$1" expected="$2" output
  shift 2
  output="$("$@" 2>&1)"
  if grep -qF -- "$expected" <<< "$output"; then
    echo "PASS  $name: $expected"
  else
    echo "FAIL  $name: expected \"$expected\", but got: $(tail -n 3 <<< "$output" | tr '\n' ' ' | cut -c1-300)"
    failed=1
  fi
}

# If this one fails, the login itself does not work, and the refusals below prove nothing
check "Model chat, open to every registered app" "HTTP 200" bash test.sh "Say hello" chat "$region"
check "Model groq" "HTTP 403" bash test.sh "Say hello" groq "$region"
check "Model version groq-20b" "HTTP 403" bash test.sh "Say hello" groq-20b "$region"
check "Tools of the MCP server deepwiki" "0 tool(s)" python3 test-mcp.py deepwiki "$region"
check "Using a tool of deepwiki" "HTTP 403" python3 test-mcp.py deepwiki read_wiki_structure repoName=Kong/kong "$region"
check "Agent ny-law" "HTTP 403" python3 test-agent.py ny-law "$region"
exit "$failed"
