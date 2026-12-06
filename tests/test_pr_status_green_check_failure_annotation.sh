#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# A step under continue-on-error that fails leaves its check green. Only a
# failure annotation on the run says so ("Process completed with exit code
# 1."). On lufox-digital/agent-system-evals#132 the advisory
# benchmark-version check failed that way, pr-status.sh answered NEXT: merge,
# and only a reviewer noticed the missing version bump.
#
# pr-status.sh now lists such checks as checks.passed_with_failure and prints a
# "step failed" line; NEXT stays "merge". pr-merge.sh refuses the merge (exit 2)
# unless --accept-step-failures is given.
#
# Runs against a stubbed gh and a stubbed pr-status.sh: no network, no repo.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATUS_SCRIPT="$ROOT/skills/git-workflow/scripts/pr-status.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT

fail=0

printf '%s\n' '[]' > "$STUB_DIR/rules.json"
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

# case_status <name> <annotations-json> <conclusion> <line: shown|absent> <listed names>
# annotations-json is the list of {message, annotationLevel} on the one check run.
case_status() {
  local name="$1" annotations="$2" conclusion="$3" line="$4" want="$5"
  python3 - "$STUB_DIR/graphql.json" "$annotations" "$conclusion" <<'PY'
import sys, json
path, annotations, conclusion = sys.argv[1:4]
head = "deadbeefcafe"
run = {"__typename": "CheckRun", "name": "validate", "conclusion": conclusion,
       "status": "COMPLETED", "detailsUrl": "https://example.test/run/1",
       "startedAt": "2026-01-01T00:00:00Z", "steps": {"totalCount": 9},
       "annotations": {"nodes": json.loads(annotations)}}
json.dump({"data": {"viewer": {"login": "someone"}, "repository": {
    "nameWithOwner": "o/r",
    "mergeCommitAllowed": True, "rebaseMergeAllowed": False, "squashMergeAllowed": False,
    "autoMergeAllowed": True,
    "pullRequest": {
        "number": 7, "title": "t", "state": "OPEN", "isDraft": False,
        "createdAt": "2026-09-01T10:00:00Z", "lastEditedAt": "2026-09-04T10:00:00Z",
        "mergeQueue": None, "mergeQueueEntry": None,
        "mergeable": "MERGEABLE",
        "mergeStateStatus": "CLEAN" if conclusion == "SUCCESS" else "UNSTABLE",
        "reviewDecision": "APPROVED",
        "author": {"login": "someone", "__typename": "User"},
        "baseRefName": "main", "headRefName": "f", "headRefOid": head,
        "isCrossRepository": False,
        "comments": {"nodes": []},
        "reviews": {"nodes": [{"author": {"login": "reviewer"}, "state": "APPROVED",
                               "commit": {"oid": head}, "body": ""}]},
        "reviewRequests": {"nodes": []},
        "reviewThreads": {"nodes": []},
        "commits": {"nodes": [{"commit": {"oid": head, "committedDate": "2026-09-03T10:00:00Z",
            "statusCheckRollup": {
            "state": conclusion, "contexts": {"pageInfo": {"hasNextPage": False}, "nodes": [run]}}}}]},
        "allCommits": {"nodes": [{"commit": {"oid": head, "signature": {"isValid": True}}}]},
    }}}}, open(path, "w"))
PY
  local text json got_line got_names
  text="$(PATH="$STUB_DIR:$PATH" bash "$STATUS_SCRIPT" -R o/r 7)"
  json="$(PATH="$STUB_DIR:$PATH" bash "$STATUS_SCRIPT" -R o/r 7 --json)"
  if grep -q -F '  step failed : validate passed, but the run carries a failure annotation (Process completed with exit code 1.)' <<<"$text"; then
    got_line=shown
  else
    got_line=absent
  fi
  got_names="$(jq -r '[.checks.passed_with_failure[]?.name] | join(",")' <<<"$json")"
  if [[ "$got_line" == "$line" && "$got_names" == "$want" ]]; then
    echo "  ok   $name"
  else
    echo "  FAIL $name: line=$got_line (want $line), passed_with_failure=[$got_names] (want [$want])"
    fail=1
  fi
  if [[ "$conclusion" == "SUCCESS" ]]; then
    local got_next
    got_next="$(jq -r '.next.action' <<<"$json")"
    if [[ "$got_next" == "merge" ]]; then
      echo "  ok   $name: NEXT stays merge"
    else
      echo "  FAIL $name: next=$got_next (want merge)"
      fail=1
    fi
  fi
}

echo "pr-status.sh: green checks with a failure annotation"

# The two annotations of agent-system-evals#132, validate run 146031830007;
# the warning is shortened, its level is what matters.
case_status "agent-system-evals#132: green run with a failure annotation" \
  '[{"message": "Process completed with exit code 1.", "annotationLevel": "FAILURE"},
    {"message": "No file matched to [requirements.txt]", "annotationLevel": "WARNING"}]' \
  SUCCESS shown validate
case_status "a warning alone is not listed" \
  '[{"message": "No file matched to [requirements.txt]", "annotationLevel": "WARNING"}]' \
  SUCCESS absent ""
case_status "no annotations: not listed" '[]' SUCCESS absent ""
# A red check is reported as failing already; listing it here too would say
# "passed" about a check that did not.
case_status "a failed check is not listed as passed" \
  '[{"message": "Process completed with exit code 1.", "annotationLevel": "FAILURE"}]' \
  FAILURE absent ""

echo "pr-merge.sh: refuses a green check with a failed step"

MERGE_DIR="$STUB_DIR/merge"
mkdir -p "$MERGE_DIR/bin"
cp "$ROOT/skills/git-workflow/scripts/pr-merge.sh" "$MERGE_DIR/pr-merge.sh"
# The repository reads pr-merge.sh makes before the merge command: no
# auto-deletion of head branches, no pull request based on this one.
cat > "$MERGE_DIR/bin/gh" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *delete_branch_on_merge*) echo false ;;
  *" pr list "*|*/pulls*) echo "" ;;
  *) echo "" ;;
esac
STUB
chmod +x "$MERGE_DIR/bin/gh"
# make_status <passed_with_failure-json>
make_status() {
  cat > "$MERGE_DIR/status.json" <<JSON
{
  "repo": "o/r", "number": 7, "queue_active": true, "state": "OPEN",
  "merge_methods": ["merge"], "head": "f", "base": "main", "cross_repository": false,
  "checks": {"passed_with_failure": $1},
  "next": {"action": "merge", "why": "clean", "method": "--merge"}
}
JSON
  cat > "$MERGE_DIR/pr-status.sh" <<STATUS
#!/usr/bin/env bash
case " \$* " in
  *" --json "*) cat "$MERGE_DIR/status.json" ;;
  *) echo "NEXT: stub" ;;
esac
STATUS
  chmod +x "$MERGE_DIR/pr-status.sh"
}

STEP='[{"name": "validate", "message": "Process completed with exit code 1.", "url": "https://example.test/run/1"}]'

make_status "$STEP"
out="$(PATH="$MERGE_DIR/bin:$PATH" bash "$MERGE_DIR/pr-merge.sh" -R o/r 7 --dry-run 2>&1)"; rc=$?
if [[ "$rc" == 2 && "$out" == *"validate: Process completed with exit code 1. (https://example.test/run/1)"* \
      && "$out" == *"--accept-step-failures"* ]]; then
  echo "  ok   refused with exit 2, names the check and the flag"
else
  echo "  FAIL refusal: rc=$rc, output: $out"
  fail=1
fi

out="$(PATH="$MERGE_DIR/bin:$PATH" bash "$MERGE_DIR/pr-merge.sh" -R o/r 7 --dry-run --accept-step-failures 2>&1)"; rc=$?
if [[ "$rc" == 0 && "$out" == *"gh pr merge 7"* ]]; then
  echo "  ok   --accept-step-failures reaches the merge command"
else
  echo "  FAIL accepted: rc=$rc, output: $out"
  fail=1
fi

make_status '[]'
out="$(PATH="$MERGE_DIR/bin:$PATH" bash "$MERGE_DIR/pr-merge.sh" -R o/r 7 --dry-run 2>&1)"; rc=$?
if [[ "$rc" == 0 && "$out" == *"gh pr merge 7"* ]]; then
  echo "  ok   no failed step: merge command without the flag"
else
  echo "  FAIL clean: rc=$rc, output: $out"
  fail=1
fi

exit "$fail"
