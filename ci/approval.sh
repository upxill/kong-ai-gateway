#!/usr/bin/env bash
# The conversation around a plan, held in a GitHub issue. Used by the workflows.
#   ask       open an issue that shows the plan in proposal/ and asks for a decision
#   decide    read the comment. Sets the step outputs decision, plan and deletes
#   finish    write the result in the issue, and close it when the plan was applied
set -euo pipefail
cd "$(dirname "$0")/.."
LABEL=konnect-plan
RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY/actions/runs"

# Tells the person who commented why nothing happened
refuse() {
  gh issue comment "$ISSUE" --body "$1"
  echo "::error::$1"
  exit 1
}

case "${1:-}" in
  ask)
    if [ ! -s proposal/east.changes ] && [ ! -s proposal/west.changes ]; then
      echo "Nothing to approve"
      exit 0
    fi
    grep -q ^PASS proposal/checks || { echo "::error::The plan was not checked"; exit 1; }
    region="$(cat proposal/region)"
    total="$(cat proposal/*.changes | wc -l | tr -d ' ')"
    deletes="$(cat proposal/*.changes | grep -c delete || true)"
    answer="approve $region"
    failed="$(grep -c ^FAIL proposal/checks || true)"
    {
      echo "**Nothing has been changed yet.** This plan is for **$region**, made from commit $(cut -c1-7 proposal/commit)."
      echo
      if [ "$deletes" -gt 0 ]; then
        answer="approve $region deletes"
        echo "> [!WARNING]"
        echo "> This plan deletes or replaces $deletes item(s) in Konnect."
        echo
      fi
      echo "| Comment | What happens |"
      echo "|---|---|"
      [ "$failed" -gt 0 ] || echo "| \`$answer\` | Checks everything again, then applies exactly this plan |"
      echo "| \`reject\` | Closes this without changing anything |"
      echo
      echo "### Checks"
      if [ "$failed" -gt 0 ]; then
        echo "**This plan cannot be approved,** because $failed check(s) failed."
      fi
      echo '```'
      cat proposal/checks
      echo '```'
      for file in proposal/*.changes; do
        name="$(basename "$file" .changes)"
        echo
        echo "### $name"
        echo '```'
        if [ -s "$file" ]; then cat "$file"; else echo "no changes"; fi
        echo '```'
        # An issue can hold 65,536 characters
        echo "<details><summary>Full plan for $name</summary>"
        echo
        echo '````'
        head -c 25000 "proposal/$name.txt"
        echo
        echo '````'
        echo "</details>"
      done
      echo
      echo "The complete plan is also in [the run that made it]($RUN_URL/$GITHUB_RUN_ID). It expires after 3 days."
      echo "<!-- plan:$GITHUB_RUN_ID region:$region -->"
    } > proposal/issue.md
    title="Approve plan for $region: $total change(s)"
    [ "$failed" -eq 0 ] || title="Plan for $region failed $failed check(s)"
    gh label create "$LABEL" --description "A Konnect plan waiting for a decision" --color B26A00 --force
    url="$(gh issue create --title "$title" --label "$LABEL" \
      --assignee "$GITHUB_ACTOR" --body-file proposal/issue.md)"
    echo "::notice::Waiting for approval: $url"
    echo "**Waiting for approval:** $url" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
    ;;
  decide)
    # The comment is untrusted text: compare it, never run it
    text="$(printf %s "$COMMENT" | tr -d '\r' | tr '[:upper:]\n' '[:lower:] ' | sed 's/^ *//; s/ *$//')"
    deletes=false
    case "$text" in
      "approve east"|"approve west"|"approve both") decision=approve ;;
      "approve east deletes"|"approve west deletes"|"approve both deletes") decision=approve; deletes=true ;;
      approve|"approve deletes") decision=unclear ;;
      reject) decision=reject ;;
      *) echo "Not a decision"; echo "decision=none" >> "$GITHUB_OUTPUT"; exit 0 ;;
    esac
    # Someone may have decided while this run was waiting for another one
    if [ "$(gh issue view "$ISSUE" --json state --jq .state)" != OPEN ]; then
      echo "This plan was already decided"
      echo "decision=none" >> "$GITHUB_OUTPUT"
      exit 0
    fi
    permission="$(gh api "repos/$GITHUB_REPOSITORY/collaborators/$GITHUB_ACTOR/permission" --jq .permission)"
    case "$permission" in
      admin|write) ;;
      *) refuse "@$GITHUB_ACTOR cannot decide on this plan, because that needs write access." ;;
    esac
    if [ "$decision" = reject ]; then
      gh issue comment "$ISSUE" --body "Rejected by @$GITHUB_ACTOR. Nothing was changed."
      gh issue close "$ISSUE" --reason "not planned"
      echo "decision=reject" >> "$GITHUB_OUTPUT"
      exit 0
    fi
    marker="$(gh issue view "$ISSUE" --json body --jq .body | grep -oE '^<!-- plan:[0-9]+ region:(east|west|both) -->' | tail -1 || true)"
    [ -n "$marker" ] || refuse "This plan was made by an older version of the pipeline. Comment \`reject\` and run Deploy to Konnect again."
    region="${marker##*region:}"
    region="${region%% *}"
    [ "$decision" = approve ] || refuse "Please name the region, so it is clear what you approve: \`approve $region\`"
    [ "$(cut -d' ' -f2 <<< "$text")" = "$region" ] || refuse "This plan is for **$region**, not for $(cut -d' ' -f2 <<< "$text"). Nothing was changed."
    plan="${marker##*plan:}"
    plan="${plan%% *}"
    run="$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$plan" --jq '"\(.path) \(.head_branch) \(.conclusion)"')" ||
      refuse "The run of this plan no longer exists. Run Deploy to Konnect again."
    [ "$run" = ".github/workflows/deploy.yml main success" ] ||
      refuse "Run $plan is not a finished plan of main. Run Deploy to Konnect again."
    {
      echo "decision=approve"
      echo "plan=$plan"
      echo "deletes=$deletes"
    } >> "$GITHUB_OUTPUT"
    gh issue comment "$ISSUE" --body "Approved by @$GITHUB_ACTOR. [Checking it again, then applying it]($RUN_URL/$GITHUB_RUN_ID)."
    ;;
  finish)
    if [ "$RESULT" = success ]; then
      gh issue comment "$ISSUE" --body "Applied to **$(cat proposal/region)**. Konnect now matches the files, and the new state is on main."
      gh issue close "$ISSUE" --reason completed
    else
      reason="$(cat proposal/error 2>/dev/null || echo "See the run for the error.")"
      gh issue comment "$ISSUE" --body "**Not completed.** $reason

[Open the run]($RUN_URL/$GITHUB_RUN_ID)"
    fi
    ;;
  *)
    echo "Usage: bash ci/approval.sh ask | decide | finish" >&2
    exit 1
    ;;
esac
