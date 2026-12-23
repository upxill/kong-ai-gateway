#!/usr/bin/env bash
# Used by the GitHub Actions workflows.
#   plan         show what would change, on the run's summary page
#   apply        apply it. Refuses to delete anything unless ALLOW_DELETES=true
#   save-state   commit terraform.tfstate to main
set -euo pipefail
cd "$(dirname "$0")/.."
STATE=terraform/terraform.tfstate
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

tf() { terraform -chdir=terraform "$@"; }

prepare() {
  : "${KONNECT_TOKEN:?The GitHub secret KONNECT_TOKEN is missing}"
  # Without its state, Terraform would create a second AI Gateway
  [ -s "$STATE" ] || { echo "::error::$STATE is missing"; exit 1; }
  tf init -lockfile=readonly > /dev/null
}

# make_plan [options]: save a plan and show it
make_plan() {
  tf plan -out=saved.tfplan "$@"
  { echo '```'; tf show -no-color saved.tfplan; echo '```'; } >> "$SUMMARY"
}

# Lists what the saved plan would delete or replace
deletes() {
  tf show -json saved.tfplan | python3 -c 'import json, sys
for change in json.load(sys.stdin).get("resource_changes", []):
    if "delete" in change["change"]["actions"]:
        print(change["address"])'
}

case "${1:-}" in
  plan)
    prepare
    make_plan
    list="$(deletes)"
    [ -z "$list" ] || echo "::warning::This deletes or replaces: ${list//$'\n'/, }"
    ;;
  apply)
    prepare
    make_plan
    list="$(deletes)"
    if [ -n "$list" ]; then
      if [ "${ALLOW_DELETES:-false}" != true ]; then
        echo "::error::Stopped. This would delete or replace: ${list//$'\n'/, }. To accept that, run again with allow_deletes."
        exit 1
      fi
      # Move the model to its new login or provider before the old one is deleted
      make_plan -target=konnect_ai_gateway_model.chat
      if [ -n "$(deletes)" ]; then
        echo "::error::The model itself would be replaced. Apply this one by hand."
        exit 1
      fi
      tf apply saved.tfplan
      make_plan
    fi
    tf apply saved.tfplan
    echo "Checking that Konnect now matches the files"
    tf plan -detailed-exitcode
    ;;
  save-state)
    if git diff --quiet -- "$STATE"; then
      echo "The state has not changed"
      exit 0
    fi
    python3 ci/check_secrets.py
    git config user.name "github-actions[bot]"
    git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
    git add "$STATE"
    git commit -m "Update Terraform state"
    git pull --rebase origin main
    git push origin HEAD:main
    ;;
  *)
    echo "Usage: bash ci/deploy.sh plan | apply | save-state" >&2
    exit 1
    ;;
esac
