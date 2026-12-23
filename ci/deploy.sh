#!/usr/bin/env bash
# Used by the GitHub Actions workflows. REGION is east, west or both.
#   plan         show what would change, on the run's summary page
#   apply        apply it. Refuses to delete anything unless ALLOW_DELETES=true
#   save-state   commit the state files to main
set -euo pipefail
cd "$(dirname "$0")/.."
STATES=terraform/terraform.tfstate.d
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

case "${REGION:-}" in
  east|west) REGIONS="$REGION" ;;
  both) REGIONS="east west" ;;
  *) echo "Set REGION to east, west or both" >&2; exit 1 ;;
esac

tf() { terraform -chdir=terraform "$@"; }

prepare() {
  : "${KONNECT_TOKEN:?The GitHub secret KONNECT_TOKEN is missing}"
  # Without its state, Terraform would create a second AI Gateway
  for region in $REGIONS; do
    [ -s "$STATES/$region/terraform.tfstate" ] || { echo "::error::The state of $region is missing"; exit 1; }
  done
  TF_WORKSPACE="${REGIONS%% *}" tf init -lockfile=readonly > /dev/null
}

# make_plan [options]: save a plan for the current region and show it
make_plan() {
  tf plan -out="$TF_WORKSPACE.tfplan" "$@"
  { echo "### $TF_WORKSPACE"; echo '```'; tf show -no-color "$TF_WORKSPACE.tfplan"; echo '```'; } >> "$SUMMARY"
}

# Lists what the saved plan would delete or replace
deletes() {
  tf show -json "$TF_WORKSPACE.tfplan" | python3 -c 'import json, sys
for change in json.load(sys.stdin).get("resource_changes", []):
    if "delete" in change["change"]["actions"]:
        print(change["address"])'
}

apply_region() {
  if [ -n "$(deletes)" ]; then
    # Move the models to their new login or provider before the old one is deleted
    make_plan -target=konnect_ai_gateway_model.chat -target=konnect_ai_gateway_model.by_name
    if [ -n "$(deletes)" ]; then
      echo "::error::A model in $TF_WORKSPACE itself would be replaced. Apply this one by hand."
      exit 1
    fi
    tf apply "$TF_WORKSPACE.tfplan"
    make_plan
  fi
  tf apply "$TF_WORKSPACE.tfplan"
  echo "Checking that $TF_WORKSPACE now matches the files"
  tf plan -detailed-exitcode
}

case "${1:-}" in
  plan|apply)
    prepare
    # Plan every region before changing any of them
    blocked=""
    for region in $REGIONS; do
      export TF_WORKSPACE="$region"
      echo "== Plan for $region"
      make_plan
      list="$(deletes)"
      [ -z "$list" ] || { echo "::warning::In $region, this deletes or replaces: ${list//$'\n'/, }"; blocked=yes; }
    done
    [ "$1" = apply ] || exit 0
    if [ -n "$blocked" ] && [ "${ALLOW_DELETES:-false}" != true ]; then
      echo "::error::Stopped, and nothing was changed. To accept the deletes above, run again with allow_deletes."
      exit 1
    fi
    # One after the other, so a failure in the first region never reaches the second
    for region in $REGIONS; do
      export TF_WORKSPACE="$region"
      echo "== Apply to $region"
      apply_region
    done
    ;;
  save-state)
    if git diff --quiet -- "$STATES"; then
      echo "The state has not changed"
      exit 0
    fi
    python3 ci/check_secrets.py
    git config user.name "github-actions[bot]"
    git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
    git add "$STATES"
    git commit -m "Update Terraform state: $REGION"
    git pull --rebase origin main
    git push origin HEAD:main
    ;;
  *)
    echo "Usage: REGION=east bash ci/deploy.sh plan | apply | save-state" >&2
    exit 1
    ;;
esac
