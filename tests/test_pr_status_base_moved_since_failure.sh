#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: a failing run created before the newest commit on the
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

IS_FIX_CI='.next.action == "fix-ci"'
fail=0
check() { # check <name> <jq filter yielding true> <json>
    local name="$1" filter="$2" json="$3"
    if jq -e "$filter" >/dev/null <<<"$json"; then
        echo "  ok   $name"
    else
        echo "  FAIL $name: $filter" >&2; fail=1
    fi
}

# Stub `gh`.
#   BASE_TIP=<ISO time>|none — committedDate of the newest base commit;
#                              none leaves baseRef out of the answer.
#   REQUIRED=1 makes the red row a required check.
#   BASE=<branch>      — base branch name (default main).
#   FORK=1             — the head branch lives in a fork.
#   PARENTS=<n>        — parents of the branch commit (default 1; 2 is a merge).
#   STARTED=<ISO time> — startedAt of the red row (default 00:30, one minute
#                        after its run was created; later after a rerun).
#   EVENT=<event>|app  — event of the run (default pull_request); app leaves
#                        workflowRun out, as for a check of another app.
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
event = os.environ.get("EVENT", "pull_request")
if event == "app":
    suite["workflowRun"] = None
else:
    suite["workflowRun"]["event"] = event
red = {"__typename": "CheckRun", "name": "security / Composer Audit",
       "conclusion": "FAILURE", "status": "COMPLETED", "detailsUrl": "job/1",
       "startedAt": os.environ.get("STARTED", "2026-12-10T00:30:00Z"), "steps": {"totalCount": 6},
       "annotations": {"nodes": []}, "checkSuite": suite}
green = dict(red, name="build / Build", conclusion="SUCCESS", detailsUrl="job/2")
pr = {
    "number": 1, "title": "t", "state": "OPEN", "isDraft": False,
    "mergeable": "MERGEABLE",
    "mergeStateStatus": "BLOCKED" if os.environ.get("REQUIRED") == "1" else "UNSTABLE",
    "reviewDecision": "APPROVED", "author": {"login": "someone"},
    "baseRefName": os.environ.get("BASE", "main"), "headRefName": "f", "headRefOid": head,
    "isCrossRepository": os.environ.get("FORK") == "1",
    "reviews": {"nodes": [{"author": {"login": "rev"}, "state": "APPROVED",
                           "commit": {"oid": head}, "body": ""}]},
    "reviewRequests": {"nodes": []}, "reviewThreads": {"nodes": []},
    "comments": {"nodes": []},
    "commits": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": {
        "state": "FAILURE", "contexts": {"pageInfo": {"hasNextPage": False}, "nodes": [red, green]}}}}]},
    "allCommits": {"nodes": [{"commit": {"oid": head, "signature": {"isValid": True},
                                         "parents": {"totalCount": int(os.environ.get("PARENTS", "1"))}}}]},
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
check "NEXT is fix-ci"            "$IS_FIX_CI" "$out"
check "row listed"                '.checks.failing_before_base == ["security / Composer Audit"]' "$out"
check "base tip named"            '.checks.base_tip == {oid: "9a093281", committed: "2026-12-10T08:26:41Z"}' "$out"
check "why says rerun is stale"   '.next.why | contains("a rerun tests the old merge ref again")' "$out"
check "cmd is the rebase"         '.next.cmd | startswith("git fetch origin \u0027main:refs/remotes/origin/main\u0027 && git rebase \u0027origin/main\u0027 && ")' "$out"
txt=$(status_text)
case "$txt" in
    *"ran in a run created before the newest commit on main (9a093281"*) echo "  ok   text names the base tip" ;;
    *) echo "  FAIL text names the base tip" >&2; fail=1 ;;
esac

echo "case: non-required check failed, base moved after the run -> triage-ci carries the same hint"
BASE_TIP=2026-12-10T08:26:41Z make_stub
out=$(status_json)
check "NEXT is triage-ci"         '.next.action == "triage-ci"' "$out"
check "why says rerun is stale"   '.next.why | contains("rebase onto main of o/r and push")' "$out"
check "cmd is the rebase"         '.next.cmd | startswith("git fetch origin \u0027main:")' "$out"

echo "case: base tip older than the run -> no hint"
BASE_TIP=2026-12-09T23:00:00Z REQUIRED=1 make_stub
out=$(status_json)
check "NEXT is fix-ci"            "$IS_FIX_CI" "$out"
check "nothing listed"            '.checks.failing_before_base == []' "$out"
check "no hint in why"            '(.next.why | contains("old merge ref")) | not' "$out"
check "no cmd"                    '.next.cmd == null' "$out"

echo "case: the red run was re-run after the base moved -> the hint stays, the merge ref is the old one"
BASE_TIP=2026-12-10T08:26:41Z STARTED=2026-12-10T09:00:00Z REQUIRED=1 make_stub
out=$(status_json)
check "NEXT is fix-ci"            "$IS_FIX_CI" "$out"
check "row listed"                '.checks.failing_before_base == ["security / Composer Audit"]' "$out"
check "cmd is the rebase"         '.next.cmd | startswith("git fetch origin \u0027main:")' "$out"

echo "case: a red row that tests no merge ref (push run, other app) -> no hint, still fix-ci"
for ev in push app; do
    BASE_TIP=2026-12-10T08:26:41Z EVENT=$ev REQUIRED=1 make_stub
    out=$(status_json)
    check "$ev: NEXT is fix-ci"   "$IS_FIX_CI" "$out"
    check "$ev: nothing listed"   '.checks.failing_before_base == []' "$out"
    check "$ev: no cmd"           '.next.cmd == null' "$out"
done

echo "case: a base branch with a shell character in its name -> quoted in the command"
BASE='rel;touch-INJ' BASE_TIP=2026-12-10T08:26:41Z REQUIRED=1 make_stub
out=$(status_json)
check "cmd quotes the branch"     '.next.cmd | contains("git rebase \u0027origin/rel;touch-INJ\u0027 &&")' "$out"

echo "case: a fork, or a branch with a merge commit -> the reason stays, no rebase command"
for shape in FORK=1 PARENTS=2; do
    export "${shape?}"
    BASE_TIP=2026-12-10T08:26:41Z REQUIRED=1 make_stub
    unset "${shape%=*}"
    out=$(status_json)
    check "$shape: NEXT is fix-ci" "$IS_FIX_CI" "$out"
    want='rebase onto main of o/r and push'
    [[ "$shape" == PARENTS=2 ]] && want='merge main of o/r into the branch and push'
    check "$shape: why says how to get the upstream base" ".next.why | contains(\"$want\")" "$out"
    check "$shape: no cmd"        '.next.cmd == null' "$out"
done

echo "case: base tip unreadable -> no hint, no error"
BASE_TIP=none REQUIRED=1 make_stub
out=$(status_json)
check "NEXT is fix-ci"            "$IS_FIX_CI" "$out"
check "nothing listed"            '.checks.failing_before_base == []' "$out"
check "base tip null"             '.checks.base_tip == null' "$out"

exit "$fail"
