#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: two workflows that report one check name both count.
#
# lufox-digital/jira-skill#417 had the check "Skill Validation / Skill
# Validation" twice on one head: red from validate.yml, green from lint.yml,
# both workflows named "Lint". GitHub kept the pull request BLOCKED, and
# pr-status.sh showed only the newer green row and "0 fail".
# fixtures/check-rollup/jira-skill-417.json is GitHub's answer for that head.
#
# pr-merge.sh has to hold such a pull request, too.
#
# Runs both scripts against a stubbed `gh`, so it needs no network and no repo.

set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/pr-status.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT

fail=0
check_contains() { # check_contains <name> <needle> <haystack>
    case "$3" in
        *"$2"*) echo "  ok   $1" ;;
        *) echo "  FAIL $1: no '$2' in output"; fail=1 ;;
    esac
}
check_absent() { # check_absent <name> <needle> <haystack>
    case "$3" in
        *"$2"*) echo "  FAIL $1: unexpected '$2' in output"; fail=1 ;;
        *) echo "  ok   $1" ;;
    esac
}

export XDG_CACHE_HOME="$STUB_DIR/cache"

FIXTURE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fixtures/check-rollup/jira-skill-417.json"
NAME="Skill Validation / Skill Validation"

# RED=<workflow file> turns that row red and the other one green, RED=none both
# green; empty keeps the answer as GitHub gave it. REST_RED does the same for the
# check-runs of the REST API, and STATE sets mergeStateStatus. CANCEL=<workflow
# file> cancels that row. NEWER="<workflow file> ..." adds a newer run of each of
# these workflows that does not report the check. BASE is the commit date of the
# base branch.
make_stub() {
    printf '%s\n' "[{\"type\":\"required_status_checks\",\"ruleset_id\":1,\"parameters\":{\"required_status_checks\":[{\"context\":\"$NAME\"}]}}]" > "$STUB_DIR/rules.json"
    cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    repos/*/rules/branches/*) cat "$STUB_DIR/rules.json"; exit 0 ;;
    repos/*/commits/*/check-runs*) cat "$STUB_DIR/checkruns.json"; exit 0 ;;
    repos/*/commits/*/check-suites*) echo '{"check_suites":[]}'; exit 0 ;;
  esac
done
case "\$*" in
  "pr merge"*) echo "\$*" >> "$STUB_DIR/merge.log"; exit 0 ;;
  *delete_branch_on_merge*) echo false; exit 0 ;;
  "pr list"*|"api repos/o/r "*) exit 0 ;;
esac
cat "$STUB_DIR/graphql.json"
STUB
    chmod +x "$STUB_DIR/gh"
    : > "$STUB_DIR/merge.log"
    python3 - "$STUB_DIR" "$FIXTURE" "$NAME" <<'PY'
import copy, json, os, sys
stub, fixture, name = sys.argv[1:]
head, red = "863fdfa2f463", os.environ.get("RED", "")
with open(fixture, encoding="utf-8") as handle:
    rollup = json.load(handle)
rest, rest_red = [], os.environ.get("REST_RED", "")
cancel, newer = os.environ.get("CANCEL", "none"), os.environ.get("NEWER", "").split()
for row in list(rollup["contexts"]["nodes"]):
    if row.get("name") != name:
        continue
    path = row["checkSuite"]["workflowRun"]["workflow"]["resourcePath"]
    if red:
        row["conclusion"] = "FAILURE" if path.endswith("/" + red) else "SUCCESS"
        row["annotations"] = {"nodes": []}
    if path.endswith("/" + cancel):
        row["conclusion"] = "CANCELLED"
    if path.rsplit("/", 1)[1] in newer:
        extra = copy.deepcopy(row)
        extra["name"], extra["id"] = "another job", row["id"] + "-newer"
        extra["checkSuite"]["workflowRun"]["runNumber"] += 1
        rollup["contexts"]["nodes"].append(extra)
        rollup["contexts"]["totalCount"] += 1
    rest.append({"name": name, "status": "completed", "started_at": row["startedAt"],
                 "conclusion": "failure" if rest_red and path.endswith("/" + rest_red) else "success",
                 "details_url": row["detailsUrl"], "app": {"id": 15368}, "check_suite": {"id": 1}})
with open(os.path.join(stub, "checkruns.json"), "w", encoding="utf-8") as handle:
    json.dump({"check_runs": rest}, handle)
base = os.environ.get("BASE")
json.dump({"data": {"repository": {
    "nameWithOwner": "o/r",
    "mergeCommitAllowed": True, "rebaseMergeAllowed": False, "squashMergeAllowed": False,
    "pullRequest": {
        "number": 1, "title": "t", "state": "OPEN", "isDraft": False,
        "mergeable": "MERGEABLE",
        "mergeStateStatus": os.environ.get("STATE", "BLOCKED"),
        "reviewDecision": "APPROVED", "author": {"login": "someone"},
        "baseRef": {"target": {"oid": "ba5e", "committedDate": base}} if base else None,
        "baseRefName": "main", "headRefName": "f", "headRefOid": head,
        "isCrossRepository": False,
        "reviews": {"nodes": [{"author": {"login": "rev"}, "state": "APPROVED",
                               "commit": {"oid": head}, "body": ""}]},
        "reviewRequests": {"nodes": []}, "reviewThreads": {"nodes": []},
        "comments": {"nodes": []},
        "commits": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": rollup}}]},
        "allCommits": {"nodes": [{"commit": {"oid": head,
                                             "signature": {"isValid": True}}}]},
    }}}}, open(os.path.join(stub, "graphql.json"), "w", encoding="utf-8"))
PY
}

status() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 1 --json; }
merge() { PATH="$STUB_DIR:$PATH" timeout 60 bash "${SCRIPT%/*}/pr-merge.sh" -R o/r 1 "$@" 2>&1; }

echo "case: the answer of jira-skill 417 -> the red row of the other workflow counts"
make_stub
out=$(status)
check_contains "returns fix-ci"               '"action": "fix-ci"' "$out"
check_contains "names the workflow file"      "$NAME [validate.yml]" "$out"
check_absent   "does not name the green one"  "$NAME [lint.yml]" "$out"
check_contains "counts both rows"             '"total": 30' "$out"
rc=0; out=$(merge) || rc=$?
check_contains "pr-merge.sh exits 1"          "rc=1" "rc=$rc"
check_contains "pr-merge.sh names the check"  "$NAME [validate.yml]" "$out"
check_contains "nothing is merged"            "calls=0" "calls=$(wc -l < "$STUB_DIR/merge.log" | tr -d ' ')"
BASE=2026-12-28T18:00:00Z make_stub
out=$(status | jq -r '.checks.failing_before_base[]')
check_contains "old base: names the file too" "$NAME [validate.yml]" "$out"

echo "case: the newer row is the red one -> the same"
RED=lint.yml make_stub
out=$(status)
check_contains "returns fix-ci"               '"action": "fix-ci"' "$out"
check_contains "names the workflow file"      "$NAME [lint.yml]" "$out"

echo "case: both green -> the gate is open"
RED=none STATE=CLEAN make_stub
out=$(status)
check_contains "gate is open"                 '"action": "merge"' "$out"
rc=0; out=$(merge --dry-run) || rc=$?
check_contains "pr-merge.sh would merge"      "rc=0" "rc=$rc"

echo "case: the REST read shows a red row that the rollup did not have yet"
RED=none REST_RED=validate.yml make_stub
out=$(status)
check_contains "cause stays open"             '"action": "investigate"' "$out"
check_contains "the evidence flags the check" '"flag": "not-passing"' "$out"
RED=none make_stub
out=$(status)
check_absent   "no flag while both are green" '"flag": "not-passing"' "$out"

echo "case: a cancelled row stays open beside a green one of another workflow"
RED=none CANCEL=validate.yml make_stub
out=$(status)
check_contains "the gate stays shut"          '"action": "fix-ci"' "$out"
check_contains "names the workflow file"      "$NAME [validate.yml]" "$out"

echo "case: only one of the two workflows has a newer run without the check"
for one in validate.yml lint.yml; do
    RED=none NEWER="$one" make_stub
    out=$(status)
    check_contains "$one: cause stays open"   '"action": "investigate"' "$out"
done
RED=none NEWER="validate.yml lint.yml" make_stub
out=$(status)
check_contains "both: the check is stale"     '"action": "fix-required-context"' "$out"

exit "$fail"
