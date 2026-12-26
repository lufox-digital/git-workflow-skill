#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: commits that name an AI agent are reported on a repository
# whose owner wants none, and nowhere else.
#
# lufox-digital/t3x-lf-http-guard#62 was merged with 15 commits whose author and
# committer were "Claude <noreply@anthropic.com>" and whose messages carried
# three such trailers; neither pr-status.sh nor pr-merge.sh said a word. Another
# project can require such a line, so the check runs only for the owners in
# PR_STATUS_NO_AGENT_ATTRIBUTION, and it never closes the gate.
#
# Runs both scripts against a stubbed gh: no network.

set -uo pipefail
unset PR_STATUS_NO_AGENT_ATTRIBUTION

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts"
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
printf '%s\n' "\$1 \$2" >> "$STUB_DIR/calls.log"
if [ "\$1 \$2" = "pr list" ]; then exit 0; fi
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

# make_pr: writes the GraphQL answer. $REPO is the repository, $COMMITS a JSON
# list of [author, committer, message], $MORE commits that were not read.
make_pr() {
    python3 - "$STUB_DIR/graphql.json" <<'PY'
import json, os, re, sys

head = "a" * 40


def person(text):
    name, email = re.fullmatch(r"(.*) <(.*)>", text).groups()
    return {"name": name, "email": email}


commits = json.loads(os.environ["COMMITS"])
nodes = [{"commit": {"oid": f"{n:040x}", "signature": {"isValid": True},
                     "parents": {"totalCount": 1},
                     "authors": {"totalCount": 1, "nodes": [{"user": {"login": "me"}}]},
                     "author": person(a), "committer": person(c), "message": m}}
         for n, (a, c, m) in enumerate(commits, 1)]
json.dump({"data": {"viewer": {"login": "me"}, "repository": {
    "nameWithOwner": os.environ.get("REPO", "o/r"),
    "mergeCommitAllowed": True, "rebaseMergeAllowed": False, "squashMergeAllowed": False,
    "viewerPermission": "WRITE",
    "pullRequest": {
        "number": 1, "title": "t", "state": os.environ.get("STATE", "OPEN"), "isDraft": False,
        "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "reviewDecision": "APPROVED",
        "isCrossRepository": False,
        "author": {"login": os.environ.get("AUTHOR", "me"), "__typename": "User"},
        "baseRefName": "main", "headRefName": "f", "headRefOid": head,
        "comments": {"nodes": []},
        "reviewRequests": {"nodes": []},
        "reviewThreads": {"nodes": []},
        "reviews": {"nodes": [{"author": {"login": "reviewer", "__typename": "User"},
                               "state": "APPROVED", "commit": {"oid": head}, "body": ""}]},
        "commits": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": None}}]},
        "allCommits": {"totalCount": len(nodes) + int(os.environ.get("MORE", "0")),
                       "nodes": nodes},
    }}}}, open(sys.argv[1], "w"))
PY
}
status() { PATH="$STUB_DIR:$PATH" bash "$ROOT/pr-status.sh" -R "$REPO" 1 "$@"; }
marks() { status --json | jq -c '.agent_attribution'; }

# one <author> <committer> <message> -> COMMITS with that single commit
one() { COMMITS=$(jq -cn --arg a "$1" --arg c "$2" --arg m "$3" '[[$a, $c, $m]]'); }
ME='Jo Doe <jo@example.org>'
CLAUDE='Claude <noreply@anthropic.com>'
export REPO COMMITS

echo "case 1: the first commit of typo3_http_guard#62 (session id replaced)"
REPO=lufox-digital/typo3_http_guard
one "$CLAUDE" "$CLAUDE" 'fix(transport): apply the address family before pinning a connection

The request option "force_ip_resolve" went to libcurl next to the pin of
the approved addresses.

Signed-off-by: Claude <noreply@anthropic.com>
Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>
Claude-Session: https://claude.ai/code/session_EXAMPLE'
make_pr
out=$(status)
says "warning with the count and the owner" "WARNING — 1 commit(s) name an AI agent, and lufox-digital wants none" "$out"
says "commit and marks named" "00000000 fix(transport): apply the address family before pinning a connection — author, committer, Signed-off-by, Co-Authored-By, Claude-Session" "$out"
says "the gate is not closed" "NEXT: merge" "$out"
check "--json names the commit" \
  '[{"oid":"0000000000000000000000000000000000000001","headline":"fix(transport): apply the address family before pinning a connection","marks":["author","committer","Signed-off-by","Co-Authored-By","Claude-Session"]}]' \
  "$(marks)"

echo "case 2: pr-merge.sh warns once and still merges"
rc=0
err=$(PATH="$STUB_DIR:$PATH" bash "$ROOT/pr-merge.sh" -R "$REPO" 1 --dry-run 2>&1 >"$STUB_DIR/out") || rc=$?
check "exit 0" "0" "$rc"
says "merge command printed" "gh pr merge 1 --repo lufox-digital/typo3_http_guard --merge" "$(cat "$STUB_DIR/out")"
check "one warning" "1" "$(grep -c 'pr-merge: WARNING: 1 commit(s) of lufox-digital/typo3_http_guard#1 name an AI agent' <<<"$err")"
says "commit named" "00000000 fix(transport)" "$err"

echo "case 3: another owner is not checked, and that is not an empty list"
REPO=some-org/tool; make_pr
says_not "no warning" "attribution" "$(status)"
check "--json is null" "null" "$(marks)"
err=$(PATH="$STUB_DIR:$PATH" bash "$ROOT/pr-merge.sh" -R "$REPO" 1 --dry-run 2>&1 >/dev/null)
says_not "pr-merge.sh is silent" "WARNING" "$err"

echo "case 4: the owner list is configurable, and an empty value switches it off"
check "own organisation, other case, second entry" "1" \
  "$(PR_STATUS_NO_AGENT_ATTRIBUTION='other, Some-Org' marks | jq length)"
REPO=lufox-digital/x; make_pr
check "empty value" "null" "$(PR_STATUS_NO_AGENT_ATTRIBUTION='' marks)"
check "a list replaces the default" "null" "$(PR_STATUS_NO_AGENT_ATTRIBUTION=some-org marks)"

echo "case 5: each mark alone is found"
mark() { # mark <name> <expected marks> <author> <message>
    one "$3" "$ME" "$4"; make_pr
    check "$1" "$2" "$(marks | jq -c '.[0].marks // []')"
}
mark "author" '["author"]' "$CLAUDE" 'fix: x'
mark "co-author by address" '["Co-authored-by"]' "$ME" $'fix: x\n\nCo-authored-by: Cursor <cursoragent@cursor.com>'
mark "Copilot co-author" '["Co-authored-by"]' "$ME" $'fix: x\n\nCo-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>'
mark "Copilot agent as author" '["author"]' 'copilot-swe-agent[bot] <198982749+Copilot@users.noreply.github.com>' 'fix: x'
mark "sign-off" '["Signed-off-by"]' "$ME" $'fix: x\n\nSigned-off-by: Claude <noreply@anthropic.com>'
mark "Assisted-by" '["Assisted-by"]' "$ME" $'fix: x\n\nAssisted-by: Claude:claude-opus'
mark "session link in the text" '["claude.ai session link"]' "$ME" $'fix: x\n\nhttps://claude.ai/code/session_EXAMPLE'
mark "Generated with, emoji and link" '["Generated with"]' "$ME" $'fix: x\n\n\360\237\244\226 Generated with [Claude Code](https://claude.com/claude-code)'
mark "CRLF message" '["Co-authored-by"]' "$ME" $'fix: x\r\n\r\nCo-authored-by: Claude <noreply@anthropic.com>\r\n'
one "$ME" "$CLAUDE" 'fix: x'; make_pr
check "committer" '["committer"]' "$(marks | jq -c '.[0].marks')"

mark "Claude app" '["author"]' 'claude[bot] <209825114+claude[bot]@users.noreply.github.com>' 'fix: x'
mark "Claude coding agent as co-author" '["Co-authored-by"]' "$ME" $'fix: x\n\nCo-authored-by: anthropic-code-agent[bot] <242468646+Claude@users.noreply.github.com>'
mark "Codex coding agent" '["author"]' 'openai-code-agent[bot] <242516109+Codex@users.noreply.github.com>' 'fix: x'
mark "Cursor app" '["author"]' 'cursor[bot] <206951365+cursor[bot]@users.noreply.github.com>' 'fix: x'

echo "case 6: people, bots and prose are no agents"
none() { # none <name> <author> <message>
    one "$2" 'GitHub <noreply@github.com>' "$3"; make_pr
    check "$1" "[]" "$(marks)"
}
none "Renovate" 'renovate[bot] <29139614+renovate[bot]@users.noreply.github.com>' 'chore(deps): update x'
none "Dependabot" 'dependabot[bot] <49699333+dependabot[bot]@users.noreply.github.com>' $'build: bump x\n\nSigned-off-by: dependabot[bot] <support@github.com>'
none "github-actions" 'github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>' 'chore: sync'
none "a person called Claude" 'Claude Dupont <claude@example.org>' $'fix: x\n\nCo-authored-by: Claude <claude@example.org>\nSigned-off-by: Devin Roe <devin@example.org>'
none "a person whose login is a product name" 'Claude <1234+claude@users.noreply.github.com>' 'fix: x'
none "a generator that is no agent" "$ME" $'chore: x\n\nGenerated with protoc 29'
none "a message about the marks" "$ME" $'docs: x\n\nDrop the "Generated with Claude Code" footer and the Co-authored-by trailer of Claude.'

echo "case 7: a branch longer than one page says how much was read"
one "$CLAUDE" "$ME" 'fix: x'; MORE=150 make_pr
says "the gap is named" "(only 1 of 151 commits were read)" "$(status)"

echo "case 8: the advice fits the state and the reader"
one "$CLAUDE" "$ME" 'fix: x'; make_pr
says "own pull request" "wants none; rewrite them before the merge" "$(status)"
AUTHOR=other make_pr
says "somebody else's pull request" "wants none; ask the author to rewrite them before the merge" "$(status)"
STATE=MERGED make_pr
says "merged" "wants none; they are part of the history now" "$(status)"

echo "case 9: the check costs no extra API call"
one "$CLAUDE" "$ME" 'fix: x'; make_pr
: > "$STUB_DIR/calls.log"; status >/dev/null; on=$(wc -l < "$STUB_DIR/calls.log")
: > "$STUB_DIR/calls.log"; PR_STATUS_NO_AGENT_ATTRIBUTION='' status >/dev/null; off=$(wc -l < "$STUB_DIR/calls.log")
check "same number of gh calls" "$off" "$on"
says "the query asks for the fields" "message author{ name email } committer{ name email }" "$(cat "$STUB_DIR/query.log")"

if [ "$fail" -eq 0 ]; then
    echo "all pass"
else
    echo "FAILURES"
    exit 1
fi
