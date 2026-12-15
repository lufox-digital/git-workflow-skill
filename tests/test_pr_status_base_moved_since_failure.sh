#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: a failing run that started before the newest commit on the
# base branch is named, and NEXT points at a rebase instead of leaving a rerun
# open.
#
# Why this is a test: on lufox-digital/typo3-demo#599 (2026-12-10) the
# composer audit job was red because of vulnerable packages that #600 then
# fixed on main. A `gh run rerun` of the red run checked out the merge ref the
# run was created with, PR plus the OLD main, and stayed red; only a rebase
# onto main turned it green. pr-status.sh said fix-ci/triage-ci and did not
# mention that the base had moved since the run.
#
# Runs pr-status.sh against a stubbed `gh`, so it needs no network and no repo.

set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/pr-status.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT
export XDG_CACHE_HOME="$STUB_DIR/cache"

fail=0
check() { # check <name> <jq filter yielding true> <json>
    if jq -e "$2" >/dev/null <<<"$3"; then
        echo "  ok   $1"
    else
        echo "  FAIL $1: $2"; fail=1
    fi
}

# Stub `gh`.
#   BASE_TIP=<ISO time>|none — committedDate of the newest base commit;
#                              none leaves baseRef out of the answer.
#   REQUIRED=1 makes the red row a required check.
make_stub() {
    python3 - "$STUB_DIR/rules.json" <<'PY2'
import json, os, sys
ctx = [{"context": "security / Composer Audit"}] if os.environ.get("REQUIRED") == "1" else []
rules = [{"type": "required_status_checks", "parameters": {"required_status_checks": ctx}}] if ctx else []
json.dump(rules, open(sys.argv[1], "w"))
PY2
    cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    repos/*/rules/branches/*) cat "$STUB_DIR/rules.json"; exit 0 ;;
  esac
done
cat "$STUB_DIR/graphql.json"
STUB
    chmod +x "$STUB_DIR/gh"
    python3 - "$STUB_DIR/graphql.json" <<'PY'
import sys, json, os
head = "deadbeefcafe"
suite = {"status": "COMPLETED", "workflowRun": {
    "databaseId": 7, "runNumber": 1, "event": "pull_request",
    "createdAt": "2026-12-10T00:29:00Z", "url": "run/7",
    "workflow": {"databaseId": 70, "name": "Security"}}}
red = {"__typename": "CheckRun", "name": "security / Composer Audit",
       "conclusion": "FAILURE", "status": "COMPLETED", "detailsUrl": "job/1",
       "startedAt": "2026-12-10T00:30:00Z", "steps": {"totalCount": 6},
       "annotations": {"nodes": []}, "checkSuite": suite}
green = dict(red, name="build / Build", conclusion="SUCCESS", detailsUrl="job/2")
pr = {
    "number": 1, "title": "t", "state": "OPEN", "isDraft": False,
    "mergeable": "MERGEABLE",
    "mergeStateStatus": "BLOCKED" if os.environ.get("REQUIRED") == "1" else "UNSTABLE",
    "reviewDecision": "APPROVED", "author": {"login": "someone"},
    "baseRefName": "main", "headRefName": "f", "headRefOid": head,
    "isCrossRepository": False,
    "reviews": {"nodes": [{"author": {"login": "rev"}, "state": "APPROVED",
                           "commit": {"oid": head}, "body": ""}]},
    "reviewRequests": {"nodes": []}, "reviewThreads": {"nodes": []},
    "comments": {"nodes": []},
    "commits": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": {
        "state": "FAILURE", "contexts": {"pageInfo": {"hasNextPage": False}, "nodes": [red, green]}}}}]},
    "allCommits": {"nodes": [{"commit": {"oid": head, "signature": {"isValid": True}}}]},
}
tip = os.environ["BASE_TIP"]
if tip != "none":
    pr["baseRef"] = {"target": {"oid": "9a0932811baf632d01452aed34fa97d9ac759a94", "committedDate": tip}}
json.dump({"data": {"repository": {
    "nameWithOwner": "o/r",
    "mergeCommitAllowed": True, "rebaseMergeAllowed": False, "squashMergeAllowed": False,
    "pullRequest": pr}}}, open(sys.argv[1], "w"))
PY
}

status_json() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 1 --json; }
status_text() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 1; }

echo "case: required check failed, base moved after the run started -> fix-ci names it and the rebase"
BASE_TIP=2026-12-10T08:26:41Z REQUIRED=1 make_stub
out=$(status_json)
check "NEXT is fix-ci"            '.next.action == "fix-ci"' "$out"
check "row listed"                '.checks.failing_before_base == ["security / Composer Audit"]' "$out"
check "base tip named"            '.checks.base_tip == {oid: "9a093281", committed: "2026-12-10T08:26:41Z"}' "$out"
check "why says rerun is stale"   '.next.why | contains("a rerun tests the old merge ref again")' "$out"
check "cmd is the rebase"         '.next.cmd | startswith("git fetch origin main:refs/remotes/origin/main && git rebase origin/main")' "$out"
txt=$(status_text)
case "$txt" in
    *"ran before the newest commit on main (9a093281"*) echo "  ok   text names the base tip" ;;
    *) echo "  FAIL text names the base tip"; fail=1 ;;
esac

echo "case: non-required check failed, base moved after the run -> triage-ci carries the same hint"
BASE_TIP=2026-12-10T08:26:41Z make_stub
out=$(status_json)
check "NEXT is triage-ci"         '.next.action == "triage-ci"' "$out"
check "why says rerun is stale"   '.next.why | contains("rebase onto main and push")' "$out"
check "cmd is the rebase"         '.next.cmd | startswith("git fetch origin main")' "$out"

echo "case: base tip older than the run -> no hint"
BASE_TIP=2026-12-09T23:00:00Z REQUIRED=1 make_stub
out=$(status_json)
check "NEXT is fix-ci"            '.next.action == "fix-ci"' "$out"
check "nothing listed"            '.checks.failing_before_base == []' "$out"
check "no hint in why"            '(.next.why | contains("old merge ref")) | not' "$out"
check "no cmd"                    '.next.cmd == null' "$out"

echo "case: base tip unreadable -> no hint, no error"
BASE_TIP=none REQUIRED=1 make_stub
out=$(status_json)
check "NEXT is fix-ci"            '.next.action == "fix-ci"' "$out"
check "nothing listed"            '.checks.failing_before_base == []' "$out"
check "base tip null"             '.checks.base_tip == null' "$out"

exit "$fail"
