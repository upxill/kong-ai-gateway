#!/usr/bin/env bash
# Used by the GitHub Actions workflows.
#   plan         show what would change in REGION: east, west or both
#   propose      the same, and save the plan in proposal/ for approval
#   apply        apply the plan in proposal/. Needs ALLOW_DELETES=true if it deletes anything
#   save-state   commit the state files to main
set -euo pipefail
cd "$(dirname "$0")/.."
STATES=terraform/terraform.tfstate.d
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

tf() { terraform -chdir=terraform "$@"; }

fail() { echo "::error::$1"; exit 1; }

choose_regions() {
  case "${1:-}" in
    east|west) REGIONS="$1" ;;
    both) REGIONS="east west" ;;
    *) fail "The region must be east, west or both" ;;
  esac
}

prepare() {
  : "${KONNECT_TOKEN:?The GitHub secret KONNECT_TOKEN is missing}"
  # Without its state, Terraform would create a second AI Gateway
  for region in $REGIONS; do
    [ -s "$STATES/$region/terraform.tfstate" ] || fail "The state of $region is missing"
  done
  TF_WORKSPACE="${REGIONS%% *}" tf init -lockfile=readonly > /dev/null
}

# make_plan [options]: save a plan for the current region
make_plan() { tf plan -out="$TF_WORKSPACE.tfplan" "$@"; }

# changes [delete]: what a saved plan would do, one line each. With "delete", only what it deletes
changes() {
  tf show -json "$TF_WORKSPACE.tfplan" | python3 -c 'import json, sys
for change in json.load(sys.stdin).get("resource_changes", []):
    actions = change["change"]["actions"]
    if actions not in (["no-op"], ["read"]) and (len(sys.argv) < 2 or "delete" in actions):
        print("/".join(actions), change["address"])' "$@"
}

make_plans() {
  for region in $REGIONS; do
    export TF_WORKSPACE="$region"
    echo "== Plan for $region"
    make_plan
    { echo "### $region"; echo '```'; tf show -no-color "$region.tfplan"; echo '```'; } >> "$SUMMARY"
    list="$(changes delete)"
    if [ -n "$list" ]; then
      echo "::warning::In $region, this deletes or replaces: ${list//$'\n'/, }"
      echo "**Warning:** in $region, this deletes or replaces something. Approving it needs \`allow_deletes\`." >> "$SUMMARY"
    fi
  done
}

# Stop if a new plan does anything that was not in the approved one
only_approved() {
  extra="$(changes | sort | comm -23 - <(sort "proposal/$TF_WORKSPACE.changes"))"
  [ -z "$extra" ] || fail "Stopped. In $TF_WORKSPACE, this was not in the approved plan: ${extra//$'\n'/, }"
}

apply_region() {
  if grep -q delete "proposal/$TF_WORKSPACE.changes"; then
    # Same changes in a safe order: move the models to their new login or provider, then delete the old one
    make_plan -target=konnect_ai_gateway_model.chat -target=konnect_ai_gateway_model.by_name
    [ -z "$(changes delete)" ] || fail "A model in $TF_WORKSPACE itself would be replaced. Apply this one by hand."
    only_approved
    tf apply "$TF_WORKSPACE.tfplan"
    make_plan
    only_approved
  else
    cp "proposal/$TF_WORKSPACE.tfplan" terraform/
  fi
  tf apply "$TF_WORKSPACE.tfplan"
  echo "Checking that $TF_WORKSPACE now matches the files"
  tf plan -detailed-exitcode
}

case "${1:-}" in
  plan)
    choose_regions "${REGION:-}"
    prepare
    make_plans
    ;;
  propose)
    choose_regions "${REGION:-}"
    prepare
    make_plans
    rm -rf proposal
    mkdir proposal
    echo "$REGION" > proposal/region
    git rev-parse HEAD > proposal/commit
    for region in $REGIONS; do
      export TF_WORKSPACE="$region"
      cp "terraform/$region.tfplan" proposal/
      changes > "proposal/$region.changes"
    done
    if [ -s proposal/east.changes ] || [ -s proposal/west.changes ]; then
      message="Nothing has been changed yet. To approve this plan, start **Approve and apply** with plan number \`${GITHUB_RUN_ID:-}\`"
      echo "$message" >> "$SUMMARY"
      echo "::notice::To approve this plan: gh workflow run approve.yml -f plan=${GITHUB_RUN_ID:-}"
    else
      echo "Konnect already matches the files. There is nothing to approve." | tee -a "$SUMMARY"
    fi
    ;;
  apply)
    choose_regions "$(cat proposal/region)"
    # The plan is only valid for the files and state it was made from
    git diff --quiet "$(cat proposal/commit)" HEAD -- terraform certs ||
      fail "The files or the state changed after this plan was made. Run Deploy to Konnect again and review the new plan."
    if [ "${ALLOW_DELETES:-false}" != true ] && grep -hq delete proposal/*.changes; then
      fail "Stopped, and nothing was changed. This plan deletes or replaces something. To accept that, approve it with allow_deletes."
    fi
    prepare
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
    git commit -m "Update Terraform state: $(cat proposal/region 2>/dev/null || echo unknown), approved by ${GITHUB_ACTOR:-unknown}"
    git pull --rebase origin main
    git push origin HEAD:main
    ;;
  *)
    echo "Usage: bash ci/deploy.sh plan | propose | apply | save-state" >&2
    exit 1
    ;;
esac
