#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# pr-merge.sh refuses a repository whose description names it as a mirror.
#
# On 2026-12-05 a session merged pull requests in five read-only copies of
# GitLab projects. The push mirror then refused to update main of these copies.
#
# Runs pr-merge.sh against a stubbed `gh`, a stubbed pr-status.sh and a stubbed
# `sleep` that only logs, so it needs no network and does not wait.

set -uo pipefail

REAL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/pr-merge.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT
SCRIPT="$STUB_DIR/pr-merge.sh"
cp "$REAL" "$SCRIPT"

fail=0
check() { # check <name> <expected> <actual>
    local name="$1" want="$2" got="$3"
    if [[ "$want" = "$got" ]]; then
        echo "  ok   $name"
    else
        echo "  FAIL $name: expected '$want', got '$got'"
        fail=1
    fi
}
says() { # says <name> <pattern> <haystack>
    local name="$1" pattern="$2" haystack="$3"
    case "$haystack" in
        *"$pattern"*) echo "  ok   $name" ;;
        *)            echo "  FAIL $name: output does not contain '$pattern'"; fail=1 ;;
    esac
}
EXIT='exit code'

# pr-status.sh stub. The n-th --json call answers status.<n>.json if it exists,
# else status.json; status.<n>.fail makes the n-th read fail. Calls without
# --json (the one-shot gate print) go to status.log.
cat > "$STUB_DIR/pr-status.sh" <<STATUS
#!/usr/bin/env bash
case " \$* " in
  *" --json "*) ;;
  *) printf '%s\n' "\$*" >> "$STUB_DIR/status.log"; echo "NEXT: stub"; exit 0 ;;
esac
echo x >> "$STUB_DIR/json.log"
n=\$(wc -l < "$STUB_DIR/json.log" | tr -d ' ')
if [ -f "$STUB_DIR/status.\$n.fail" ]; then echo "pr-status: GraphQL error" >&2; exit 1; fi
if [ -f "$STUB_DIR/status.\$n.json" ]; then cat "$STUB_DIR/status.\$n.json"; exit 0; fi
cat "$STUB_DIR/status.json"
STATUS
chmod +x "$STUB_DIR/pr-status.sh"

# gh stub: every call is logged; pr merge succeeds; pr list finds nothing
# stacked; api graphql answers graphql.<n>.json or graphql.json, or fails.
cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$STUB_DIR/calls.log"
case "\$1 \$2" in
  "pr merge") echo "Merging pull request #745"; exit 0 ;;
  "pr list") exit 0 ;;
  "pr comment") exit 0 ;;
  "api user") echo "me"; exit 0 ;;
esac
n=\$(grep -c '^api graphql\$' "$STUB_DIR/calls.log")
if [ -f "$STUB_DIR/graphql.\$n.json" ]; then cat "$STUB_DIR/graphql.\$n.json"; exit 0; fi
if [ -f "$STUB_DIR/graphql.json" ]; then cat "$STUB_DIR/graphql.json"; exit 0; fi
echo "gh: could not reach api.github.com" >&2
exit 1
STUB
chmod +x "$STUB_DIR/gh"

cat > "$STUB_DIR/sleep" <<SLEEP
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$STUB_DIR/sleep.log"
SLEEP
chmod +x "$STUB_DIR/sleep"

reset() {
    rm -f "$STUB_DIR"/status*.json "$STUB_DIR"/status.*.fail "$STUB_DIR"/graphql*.json \
          "$STUB_DIR/status.log" "$STUB_DIR/json.log" "$STUB_DIR/sleep.log"
    : > "$STUB_DIR/calls.log"
}

# st <file> <action> <why> [queue_active] [queue_entry-json|null] [state] [extra-json]
# head and base are left out on purpose: empty trailing fields must not shift
# the queue fields read before them.
st() {
    local file="$1" action="$2" why="$3" queue="${4:-false}" entry="${5:-null}" state="${6:-OPEN}" extra='"x": 0'
    [[ -z "${7:-}" ]] || extra="$7"
    cat > "$STUB_DIR/$file" <<JSON
{
  "repo": "o/r", "number": 745, "state": "$state",
  "queue_active": $queue, "queue_entry": $entry,
  "merge_methods": ["merge", "rebase"], "cross_repository": false,
  "author": "me", "headOid": "499b3ea8deadbeef", $extra,
  "next": {"action": "$action", "why": "$why", "method": "--merge"}
}
JSON
}
#   pr <file> <state> <isInMergeQueue>
pr() {
    local file="$1" state="$2" inq="$3"
    cat > "$STUB_DIR/$file" <<JSON
{"data":{"repository":{"pullRequest":{"state":"$state","headRefOid":"499b3ea8deadbeef","isInMergeQueue":$inq,"autoMergeRequest":null}}}}
JSON
}

run() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 745 "$@" 2>"$STUB_DIR/err"; }
merges() { grep -c '^pr merge$' "$STUB_DIR/calls.log"; }

# mergeable <description> — a pull request that is ready, in such a repository
mergeable() {
    local description="$1"
    reset
    st status.json merge clean false null OPEN "\"draft\": false, \"head\": \"feature/x\", \"base\": \"main\", \"repo_description\": \"$description\""
    pr graphql.json MERGED false
}

for text in \
    'Read-only distribution mirror of https://git.example.org/group/project; managed from GitLab.' \
    'Private distribution mirror of group/project (source of truth: GitLab)' \
    'Mirror of https://git.example.org/group/project'; do
    echo "refused: $text"
    mergeable "$text"
    run --self-reviewed --wait >/dev/null; rc=$?
    check "$EXIT" "1" "$rc"
    check "never merged" "0" "$(merges)"
    check "no gh call, so no comment" "0" "$(wc -l < "$STUB_DIR/calls.log" | tr -d ' ')"
    says  "names the description" "$text" "$(cat "$STUB_DIR/err")"
done

echo "refused: control characters of the description are not printed"
mergeable 'Mirror of \u001b[2Jhttps://git.example.org'
run >/dev/null; rc=$?
check "$EXIT" "1" "$rc"
says  "prints the text without them" 'Mirror of  [2Jhttps://git.example.org' "$(cat "$STUB_DIR/err")"

for text in '' 'Tools that mirror office files' 'Mirrors for telescopes'; do
    echo "merged: description '$text'"
    mergeable "$text"
    run >/dev/null; rc=$?
    check "$EXIT" "0" "$rc"
    check "merged once" "1" "$(merges)"
done

exit "$fail"
