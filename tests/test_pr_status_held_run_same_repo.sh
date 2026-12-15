#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: a workflow run GitHub holds as action_required on a
# SAME-repository pull request keeps mergeStateStatus at UNSTABLE while every
# check is green. pr-status.sh answered "UNSTABLE: a non-required check is red",
# which was false, and never looked at the runs. Observed 2026-12-01 on
# netresearch/t3x-nr-vault#620, #621, #628, #629 and #630: a Copilot review had
# triggered the workflow through pull_request_review. `POST .../approve`
# answers 403 there, `gh run rerun <id>` cleared it
# (lufox-digital/t3x-nr-vault#633).
#
# Runs pr-status.sh against a stubbed `gh`, so it needs no network and no repo.

set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/pr-status.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT
export XDG_CACHE_HOME="$STUB_DIR/cache"

fail=0
check() { # check <name> <expected> <actual>
    if [[ "$2" == "$3" ]]; then
        echo "  ok   $1"
    else
        echo "  FAIL $1: expected '$2', got '$3'"
        fail=1
    fi
}
check_contains() { # check_contains <name> <needle> <haystack>
    case "$3" in
        *"$2"*) echo "  ok   $1" ;;
        *) echo "  FAIL $1: no '$2' in '$3'"; fail=1 ;;
    esac
}
check_absent() { # check_absent <name> <needle> <haystack>
    case "$3" in
        *"$2"*) echo "  FAIL $1: unexpected '$2' in '$3'"; fail=1 ;;
        *) echo "  ok   $1" ;;
    esac
}

# Run 46670468415 as it stood on t3x-nr-vault#621 before the re-run (attempt 1),
# beside one green run.
HELD='{"id":46670468415,"workflow_id":7,"run_number":12,"run_attempt":1,"name":"Dependency merge evaluation (observe)","event":"pull_request_review","status":"completed","conclusion":"action_required","actor":{"login":"Copilot"},"triggering_actor":{"login":"Copilot"}}'
GREEN='{"id":333,"workflow_id":8,"run_number":40,"run_attempt":1,"name":"Tests","event":"pull_request","status":"completed","conclusion":"success"}'

# stub <cross> <mergeStateStatus> <check conclusion> <runs JSON | FAIL>
# PERM: viewerPermission (WRITE unless set).
stub() {
    printf '%s\n' "$4" > "$STUB_DIR/runs.json"
    : > "$STUB_DIR/calls"
    cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    repos/*/rules/branches/*)      echo '[]'; exit 0 ;;
    repos/*/branches/*/protection) exit 1 ;;
    repos/*/actions/runs*)
      echo "\$a" >> "$STUB_DIR/calls"
      if [ "\$(cat "$STUB_DIR/runs.json")" = FAIL ]; then echo 'gh: HTTP 502' >&2; exit 1; fi
      cat "$STUB_DIR/runs.json"; exit 0 ;;
    repos/*) exit 1 ;;
  esac
done
cat "$STUB_DIR/graphql.json"
STUB
    chmod +x "$STUB_DIR/gh"
    python3 - "$STUB_DIR/graphql.json" "$1" "$2" "$3" "${PERM:-WRITE}" <<'PY'
import json, sys
out, cross, merge_state, conclusion, perm = sys.argv[1:]
head = "21910143c28ac4b2b73d40308b80eeb2d04c8089"
json.dump({"data": {
    "viewer": {"login": "cybot"},
    "repository": {
        "nameWithOwner": "o/r", "viewerPermission": perm,
        "mergeCommitAllowed": True, "rebaseMergeAllowed": False, "squashMergeAllowed": False,
        "pullRequest": {
            "number": 621, "title": "t", "state": "OPEN", "isDraft": False,
            "mergeable": "MERGEABLE", "mergeStateStatus": merge_state, "reviewDecision": None,
            "author": {"login": "someone", "__typename": "User"},
            "baseRefName": "main", "headRefName": "f", "headRefOid": head,
            "isCrossRepository": cross == "true",
            "comments": {"nodes": []},
            "reviews": {"nodes": [{"author": {"login": "rev"}, "state": "APPROVED",
                                   "commit": {"oid": head}, "body": ""}]},
            "reviewRequests": {"nodes": []},
            "reviewThreads": {"nodes": []},
            "commits": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": {
                "state": "SUCCESS", "contexts": {"pageInfo": {"hasNextPage": False}, "nodes": [
                    {"__typename": "CheckRun", "name": "unit", "status": "COMPLETED",
                     "conclusion": conclusion, "detailsUrl": "u",
                     "startedAt": "2026-12-01T10:00:00Z"}]}}}}]},
            "allCommits": {"nodes": [{"commit": {"oid": head,
                                                 "signature": {"isValid": True}}}]},
        }}}}, open(out, "w"))
PY
}
json() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 621 --json 2>/dev/null; }
action() { jq -r '.next.action' <<<"$1"; }
why() { jq -r '.next.why' <<<"$1"; }
cmd() { jq -r '.next.cmd // ""' <<<"$1"; }

echo "case: same repository, UNSTABLE, nothing red, one held run"
stub false UNSTABLE SUCCESS "{\"workflow_runs\":[$HELD,$GREEN]}"
out=$(json)
check          "no failing check in the fixture" "0" "$(jq -r '.checks.failing | length' <<<"$out")"
check          "NEXT re-runs the held run"  "rerun-ci" "$(action "$out")"
check          "cmd is the re-run, for the held run only" "gh run rerun 46670468415 --repo o/r" "$(cmd "$out")"
check_contains "why names the workflow, its event and who triggered it" \
    "Dependency merge evaluation (observe) (event pull_request_review, triggered by Copilot)" "$(why "$out")"
check_contains "why names the other way for the Actions bot" "queued by github-actions[bot] can need" "$(why "$out")"
check_absent   "why claims no refused approval" "403" "$(why "$out")"
check_absent   "why claims no red check"    "check is red" "$(why "$out")"
check          "held run is in the JSON"    "[46670468415]" "$(jq -c '[.held_runs[]?.id]' <<<"$out")"
check          "and not offered for approval" "0" "$(jq -r '.awaiting_approval | length' <<<"$out")"

# The newer runs of the same workflow on t3x-nr-vault#621 had completed, and
# the older held run still kept the PR UNSTABLE until it was re-run.
NEWER='"workflow_id":7,"run_number":13,"run_attempt":1,"name":"Dependency merge evaluation (observe)","event":"pull_request_review"'
echo "case: a newer run of the same workflow has completed — the held run is still re-run"
stub false UNSTABLE SUCCESS "{\"workflow_runs\":[{\"id\":500,$NEWER,\"status\":\"completed\",\"conclusion\":\"skipped\"},$HELD]}"
out=$(json)
check          "NEXT re-runs the held run"  "rerun-ci" "$(action "$out")"
check          "cmd names the held run"     "gh run rerun 46670468415 --repo o/r" "$(cmd "$out")"

echo "case: a newer run of the same workflow is queued — wait, no re-run"
stub false UNSTABLE SUCCESS "{\"workflow_runs\":[{\"id\":500,$NEWER,\"status\":\"queued\",\"conclusion\":null},$HELD]}"
out=$(json)
check          "NEXT is wait"               "wait" "$(action "$out")"
check_contains "why names both runs"        "run(s) 500 of the same workflow have not finished — re-run held run(s) 46670468415 after that" "$(why "$out")"
check          "no command"                 "" "$(cmd "$out")"

echo "case: an unfinished run of another workflow does not hold the re-run back"
stub false UNSTABLE SUCCESS "{\"workflow_runs\":[{\"id\":501,\"workflow_id\":8,\"name\":\"Tests\",\"event\":\"pull_request\",\"status\":\"queued\",\"conclusion\":null},$HELD]}"
out=$(json)
check          "NEXT re-runs the held run"  "rerun-ci" "$(action "$out")"

echo "case: same repository, UNSTABLE, neither a red check nor a held run"
stub false UNSTABLE SUCCESS "{\"workflow_runs\":[$GREEN]}"
out=$(json)
check          "NEXT stays triage-ci"       "triage-ci" "$(action "$out")"
check_contains "why leaves the cause open"  "cause is NOT determined" "$(why "$out")"
check_absent   "why claims no red check"    "check is red" "$(why "$out")"
check_contains "why says none is held"      "no workflow run on this head is held" "$(why "$out")"

echo "case: the runs cannot be read — said, not folded into 'none held'"
stub false UNSTABLE SUCCESS FAIL
out=$(json)
check          "NEXT stays triage-ci"       "triage-ci" "$(action "$out")"
check_contains "why leaves the cause open"  "cause is NOT determined" "$(why "$out")"
check          "held_runs is null"          "null" "$(jq -c '.held_runs' <<<"$out")"
check_contains "why says the read failed"   "could not be read" "$(why "$out")"
check_absent   "why claims no red check"    "check is red" "$(why "$out")"

for body in '' '{"workflow_runs":null}' '{"message":"x"}'; do
    echo "case: the runs answer is '$body' — not read, not 'none held'"
    stub false UNSTABLE SUCCESS "$body"
    out=$(json)
    check          "held_runs is null"          "null" "$(jq -c '.held_runs' <<<"$out")"
    check_contains "why says the read failed"   "could not be read" "$(why "$out")"
done

echo "case: READ access — handed-over names the held run, without a command"
PERM=READ stub false UNSTABLE SUCCESS "{\"workflow_runs\":[$HELD,$GREEN]}"
out=$(json)
check          "NEXT is handed-over"        "handed-over" "$(action "$out")"
check_contains "why names the held run"     "run(s) 46670468415 held as action_required" "$(why "$out")"
check_contains "and who triggered it"       "triggered by Copilot" "$(why "$out")"
check          "no command"                 "" "$(cmd "$out")"

echo "case: READ access, nothing held — handed-over claims no held run"
PERM=READ stub false UNSTABLE SUCCESS "{\"workflow_runs\":[$GREEN]}"
out=$(json)
check          "NEXT is handed-over"        "handed-over" "$(action "$out")"
check_absent   "why names no held run"      "held as action_required" "$(why "$out")"

echo "case: a really red non-required check keeps triage-ci"
stub false UNSTABLE FAILURE "{\"workflow_runs\":[$HELD]}"
out=$(json)
check          "NEXT is triage-ci"          "triage-ci" "$(action "$out")"
check_contains "why names the red check"    "failing: unit" "$(why "$out")"

echo "case: same repository, CLEAN — the runs are not fetched"
stub false CLEAN SUCCESS "{\"workflow_runs\":[$HELD]}"
out=$(json)
check          "NEXT is merge"              "merge" "$(action "$out")"
check          "no call to actions/runs"    "0" "$(wc -l < "$STUB_DIR/calls" | tr -d ' ')"
check          "held_runs is null, not read" "null" "$(jq -c '.held_runs' <<<"$out")"

echo "case: fork, UNSTABLE, held run — still the approval, not a re-run"
stub true UNSTABLE SUCCESS "{\"workflow_runs\":[$HELD,$GREEN]}"
out=$(json)
check          "NEXT is approve-workflow-runs" "approve-workflow-runs" "$(action "$out")"
check          "cmd approves the run" "gh api -X POST repos/o/r/actions/runs/46670468415/approve" "$(cmd "$out")"
check          "held_runs stays null on a fork" "null" "$(jq -c '.held_runs' <<<"$out")"

echo "case: fork, UNSTABLE, nothing held — the text makes no claim about held runs"
stub true UNSTABLE SUCCESS "{\"workflow_runs\":[$GREEN]}"
out=$(json)
check          "NEXT is triage-ci"          "triage-ci" "$(action "$out")"
check          "why is the bare statement"  "UNSTABLE, but no red check is visible. The cause is NOT determined" "$(why "$out")"

echo "case: fork, UNSTABLE, the runs cannot be read — an empty list, as before"
stub true UNSTABLE SUCCESS FAIL
out=$(json)
check          "awaiting_approval is a list" "[]" "$(jq -c '.awaiting_approval' <<<"$out")"

exit "$fail"
