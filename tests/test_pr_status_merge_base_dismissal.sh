#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: an approval that GitHub dismissed because the merge base
# moved needs a new head, so NEXT is rebase and not request-review.
#
# lufox-digital/t3x-nr-vault#692, 2026-12-23: dismissed at 14:25:06Z with "The
# merge-base changed after approval.", approved again on the same commit at
# 14:26:54Z, still REVIEW_REQUIRED; the first approval after the rebase held.
# Four more pull requests went the same way (t3x-nr-vault#606, t3x-nr-llm#1552
# and #1553, ofelia#1050). pr-status.sh asked for an approval each time.
#
# Runs pr-status.sh against a stubbed gh: no network.

set -uo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/pr-status.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT
export XDG_CACHE_HOME="$STUB_DIR/cache"

fail=0
check() { # check <name> <expected> <actual>
    if [ "$2" = "$3" ]; then
        echo "  ok   $1"
    else
        echo "  FAIL $1: expected '$2', got '$3'"
        fail=1
    fi
}
says() { # says <name> <needle> <haystack>
    case "$3" in
        *"$2"*) echo "  ok   $1" ;;
        *)      echo "  FAIL $1: output does not contain '$2'"; fail=1 ;;
    esac
}
says_not() { # says_not <name> <needle> <haystack>
    case "$3" in
        *"$2"*) echo "  FAIL $1: output wrongly contains '$2'"; fail=1 ;;
        *)      echo "  ok   $1" ;;
    esac
}

cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    repos/*/rules/branches/*) echo '[]'; exit 0 ;;
    repos/*) exit 1 ;;
    query=*) printf '%s\n' "\$a" >> "$STUB_DIR/query.log" ;;
  esac
done
cat "$STUB_DIR/graphql.json"
STUB
chmod +x "$STUB_DIR/gh"

HEAD=6614a84e00000000000000000000000000000000
OLD=0000000000000000000000000000000000000000
MOVED='The merge-base changed after approval.'
export HEAD DISMISSALS DECISION FORK PARENTS CHECK

# make_pr: DISMISSALS is a JSON list of [createdAt, message, commit].
make_pr() {
    python3 - "$STUB_DIR/graphql.json" <<'PY'
import json, os, sys

head = os.environ["HEAD"]
events = [{"createdAt": at, "dismissalMessage": message, "review": {"commit": {"oid": oid}}}
          for at, message, oid in json.loads(os.environ["DISMISSALS"])]
check = {"__typename": "CheckRun", "name": "CI", "detailsUrl": "u",
         "startedAt": "2026-12-23T11:00:00Z", "status": "COMPLETED",
         "conclusion": os.environ.get("CHECK") or "SUCCESS"}
if check["conclusion"] == "RUNNING":
    check.update(status="IN_PROGRESS", conclusion=None)
json.dump({"data": {"viewer": {"login": "me"}, "repository": {
    "nameWithOwner": os.environ.get("REPO", "o/r"),
    "mergeCommitAllowed": True, "rebaseMergeAllowed": False, "squashMergeAllowed": False,
    "viewerPermission": "WRITE",
    "pullRequest": {
        "number": 1, "title": "t", "state": "OPEN", "isDraft": False,
        "mergeable": "MERGEABLE", "mergeStateStatus": "BLOCKED",
        "reviewDecision": os.environ.get("DECISION") or "REVIEW_REQUIRED",
        "isCrossRepository": os.environ.get("FORK") == "1",
        "timelineItems": {"nodes": events},
        "author": {"login": "me", "__typename": "User"},
        "baseRefName": "main", "headRefName": "f", "headRefOid": head,
        "comments": {"nodes": []},
        "reviewRequests": {"nodes": []},
        "reviewThreads": {"nodes": []},
        "reviews": {"nodes": [{"author": {"login": "github-actions", "__typename": "Bot"},
                               "state": "APPROVED", "commit": {"oid": head}, "body": ""}]},
        "commits": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": {
            "state": "SUCCESS", "contexts": {"pageInfo": {"hasNextPage": False}, "nodes": [check]}}}}]},
        "allCommits": {"totalCount": 1, "nodes": [{"commit": {
            "oid": head, "signature": {"isValid": True},
            "parents": {"totalCount": int(os.environ.get("PARENTS") or "1")},
            "authors": {"totalCount": 1, "nodes": [{"user": {"login": "me"}}]}}}]},
    }}}}, open(sys.argv[1], "w"))
PY
}
next() { # next -> sets OUT (the whole answer) and ACTION
    make_pr
    OUT=$(PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 1 --json)
    ACTION=$(jq -r '.next.action' <<<"$OUT")
}

echo "case 1: t3x-nr-vault#692 after the renewed approval"
DISMISSALS="[[\"2026-12-23T14:25:06Z\",\"$MOVED\",\"$HEAD\"]]"
next
check "NEXT" "rebase" "$ACTION"
why=$(jq -r '.next.why' <<<"$OUT")
says "cause and time" 'dismissed the approval of 6614a84e at 2026-12-23T14:25:06Z with "The merge-base changed after approval."' "$why"
says "a new approval is no way out" "A new approval on this head does not count: rebase onto main and push" "$why"
check "command" "git fetch origin main:refs/remotes/origin/main && git rebase origin/main && git push --force-with-lease" "$(jq -r '.next.cmd' <<<"$OUT")"
says "the query asks for the dismissals" "REVIEW_DISMISSED_EVENT" "$(cat "$STUB_DIR/query.log")"

echo "case 2: running checks do not hide it, a red one comes first"
CHECK=RUNNING; next
check "NEXT while a check runs" "rebase" "$ACTION"
CHECK=FAILURE; next
check "NEXT with a red check" "triage-ci" "$ACTION"
CHECK=""

echo "case 3: a fork and a branch with merge commits get update-branch"
FORK=1; next
check "fork" "gh pr update-branch 1 --repo o/r" "$(jq -r '.next.cmd' <<<"$OUT")"
FORK=""; PARENTS=2; next
check "merge commits" "gh pr update-branch 1 --repo o/r" "$(jq -r '.next.cmd' <<<"$OUT")"
PARENTS=""

not_rebase() { # not_rebase <name>
    next
    if [ "$ACTION" = "rebase" ]; then
        echo "  FAIL $1: NEXT is rebase"; fail=1
    else
        echo "  ok   $1 (NEXT: $ACTION)"
    fi
}
echo "case 4: no rebase where that message does not explain the gate"
DISMISSALS="[[\"2026-12-23T14:25:06Z\",\"$MOVED\",\"$OLD\"]]"
not_rebase "dismissal of an older head"
DISMISSALS="[[\"2026-12-23T14:25:06Z\",\"$MOVED\",\"$HEAD\"],[\"2026-12-23T15:00:00Z\",\"The base branch was changed.\",\"$HEAD\"]]"
not_rebase "a later dismissal with another message"
DISMISSALS="[]"
not_rebase "no dismissal"
DISMISSALS="[[\"2026-12-23T14:25:06Z\",\"$MOVED\",\"$HEAD\"]]"
DECISION=APPROVED
not_rebase "the approval counts again"

if [ "$fail" -eq 0 ]; then
    echo "all pass"
else
    echo "FAILURES"
    exit 1
fi
