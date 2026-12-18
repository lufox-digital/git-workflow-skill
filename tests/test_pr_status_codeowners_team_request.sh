#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: a CLEAN pull request whose only pending review request is a
# team gets the reason and the call that withdraws it.
#
# CODEOWNERS requests its teams on every push, also where no rule requires a
# code-owner review. pr-status answered "review requested from typo3" on such a
# PR and nothing more, and the withdrawal had to be worked out by hand: the
# -f team_reviewers[]=... form is refused with 422 "reviewers wasn't supplied"
# (lufox-digital/t3x-nr-llm#1556, 2026-12-18). A user still pending keeps the
# plain answer, and a team next to a user is not withdrawn either.
#
# Runs pr-status.sh against a stubbed `gh`, so it needs no network and no repo.

set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/pr-status.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT

export XDG_CACHE_HOME="$STUB_DIR/cache"

fail=0
check() { # check <name> <expected> <actual>
    local name="$1" expected="$2" actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "  ok   $name"
    else
        echo "  FAIL $name: expected '$expected', got '$actual'"
        fail=1
    fi
}

# stub <reviewRequests nodes JSON> [reviewDecision]
stub() {
    local decision="${2:-APPROVED}"
    cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
for arg in "\$@"; do
    case "\$arg" in
        repos/*) echo '[]'; exit 0 ;;
    esac
done
cat <<'JSON'
{"data":{"repository":{"nameWithOwner":"o/r","pullRequest":{
  "number":1,"title":"t","state":"OPEN","isDraft":false,"mergeable":"MERGEABLE",
  "mergeStateStatus":"CLEAN","reviewDecision":"$decision","baseRefName":"main",
  "headRefName":"f","isCrossRepository":false,
  "author":{"login":"someone","__typename":"User"},
  "reviewRequests":{"nodes":$1},"reviewThreads":{"nodes":[]},
  "comments":{"nodes":[]},
  "latestReviews":{"nodes":[{"author":{"login":"approver","__typename":"User"},"state":"APPROVED","commit":{"oid":"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"}}]},
  "reviews":{"totalCount":1,"nodes":[{"author":{"login":"approver","__typename":"User"},"state":"APPROVED","commit":{"oid":"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"},"body":"","databaseId":1,"url":"u","submittedAt":"2026-12-18T00:00:00Z"}]},
  "commits":{"nodes":[{"commit":{"oid":"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef",
    "signature":null,"statusCheckRollup":{"state":"SUCCESS","contexts":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}]}
}}}}
JSON
STUB
    chmod +x "$STUB_DIR/gh"
}

status() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 1 --json 2>/dev/null; }

echo "case: only a team is requested"
stub '[{"requestedReviewer":{"slug":"typo3"}}]'
out=$(status)
check "action" "await-review" "$(jq -r '.next.action' <<<"$out")"
check "requested_teams" '["typo3"]' "$(jq -c '.requested_teams' <<<"$out")"
check "why names the missing rule" "true" "$(jq -r '.next.why | test("no rule requires it")' <<<"$out")"
check "withdrawal call" \
    "gh api -X DELETE repos/o/r/pulls/1/requested_reviewers --input - <<<'{\"reviewers\":[],\"team_reviewers\":[\"typo3\"]}'" \
    "$(jq -r '.next.cmd' <<<"$out")"

echo "case: a user is requested"
stub '[{"requestedReviewer":{"login":"alice"}}]'
out=$(status)
check "action" "await-review" "$(jq -r '.next.action' <<<"$out")"
check "plain reason" "review requested from alice" "$(jq -r '.next.why' <<<"$out")"
check "no withdrawal call" "null" "$(jq -r '.next.cmd' <<<"$out")"

echo "case: a team next to a user"
stub '[{"requestedReviewer":{"slug":"typo3"}},{"requestedReviewer":{"login":"alice"}}]'
out=$(status)
check "plain reason" "review requested from typo3, alice" "$(jq -r '.next.why' <<<"$out")"
check "no withdrawal call" "null" "$(jq -r '.next.cmd' <<<"$out")"

echo "case: only a team, but the review decision still blocks"
stub '[{"requestedReviewer":{"slug":"typo3"}}]' CHANGES_REQUESTED
out=$(status)
check "no withdrawal call" "null" "$(jq -r '.next.cmd // "null"' <<<"$out")"
check "not the team-only reason" "false" "$(jq -r '.next.why | test("no rule requires it")' <<<"$out")"

exit "$fail"
