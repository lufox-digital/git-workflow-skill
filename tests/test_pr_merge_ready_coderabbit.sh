#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# pr-merge.sh --wait must not merge in the gap between "ready for review" and
# the start of the CodeRabbit review.
#
# CodeRabbit skips drafts and starts when the draft state ends. Until its first
# write nothing is in flight, so the gate answers merge. Measured on
# lufox-digital/docker-development-skill#183 (2026-12-26): ready 17:37:27Z,
# queued 17:37:41Z, CodeRabbit's comment "Currently processing" 17:37:42Z, its
# check run 17:37:43Z, three findings 17:41:41Z, merged 17:43:43Z.
#
# Runs pr-merge.sh with the real pr-status.sh against a stubbed gh, so it needs
# no network. sleep really sleeps for one second and only logs longer waits.

set -uo pipefail

SCRIPTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT
export XDG_CACHE_HOME="$STUB_DIR/cache"

HEAD=ad9cee526d6c92d10502cc3d0c05538e1555af31
BASE=ebb2250ca810f399ddd65bef2c4e5958e3a9d890

fail=0
check() { # check <name> <expected> <actual>
    local name="$1" want="$2" got="$3"
    if [[ "$want" == "$got" ]]; then
        echo "  ok   $name"
    else
        echo "  FAIL $name: expected '$want', got '$got'"
        fail=1
    fi
}
exits() { # exits <expected>: the exit code in rc
    local want="$1"
    check "exit code" "$want" "$rc"
}
says() { # says <name> <pattern> <haystack>
    local name="$1" pattern="$2" text="$3"
    case "$text" in
        *"$pattern"*) echo "  ok   $name" ;;
        *)            echo "  FAIL $name: output does not contain '$pattern'"; fail=1 ;;
    esac
}

# gh stub: the n-th gate query answers gate.<n>.json if it exists, else
# gate.json; the outcome query answers merged at HEAD.
cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$STUB_DIR/calls.log"
case "\$1 \$2" in
  "pr merge") echo "Merging pull request #183"; exit 0 ;;
  "pr list"|"pr comment") exit 0 ;;
  "api user") echo "me"; exit 0 ;;
  "api repos/o/r/rules/branches/"*) echo '[]'; exit 0 ;;
esac
case "\$*" in
  *isInMergeQueue*) echo '{"data":{"repository":{"pullRequest":{"state":"MERGED","headRefOid":"$HEAD","isInMergeQueue":false,"autoMergeRequest":null}}}}'; exit 0 ;;
  *viewerPermission*)
    echo x >> "$STUB_DIR/gate.log"
    n=\$(wc -l < "$STUB_DIR/gate.log" | tr -d ' ')
    if [ -f "$STUB_DIR/gate.\$n.json" ]; then cat "$STUB_DIR/gate.\$n.json"; else cat "$STUB_DIR/gate.json"; fi
    exit 0 ;;
esac
echo "gh stub: unexpected call \$1 \$2" >&2
exit 1
STUB
cat > "$STUB_DIR/sleep" <<SLEEP
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$STUB_DIR/sleep.log"
[ "\$1" -gt 1 ] || /bin/sleep "\$1"
SLEEP
chmod +x "$STUB_DIR/gh" "$STUB_DIR/sleep" || { echo "setup: cannot make the fakes executable" >&2; exit 2; }

# The deciding lines of CodeRabbit's one comment on #183, as edited over time.
CR_DRAFT='<!-- This is an auto-generated comment: skip review by coderabbit.ai -->
> ## Draft PR not reviewed
> Draft PRs are not automatically reviewed by default.'
CR_RANGE="Reviewing files that changed from the base of the PR and between $BASE and $HEAD."
CR_RUNNING="<!-- This is an auto-generated comment: review in progress by coderabbit.ai -->
> Currently processing new changes in this PR. This may take a few minutes, please wait...
$CR_RANGE"
CR_CLEAN="No actionable comments were generated in the recent review.
$CR_RANGE"
# A summary of an earlier head, named only as a short SHA.
CR_SHORT="**Merge Risk:** Minimal · up to \`2cf7a\`"
CR_LIMITED="<!-- rate limited by coderabbit.ai -->
$CR_RANGE"
CR_SUMMARY="Walkthrough
o is on CodeRabbit Free, which includes PR summaries. Ask your admin to upgrade for code reviews.
$CR_RANGE"

# gate <file> <seconds since ready|never> <CodeRabbit comment|-> [attested|open]
#      [CodeRabbit check: none|running|ended] [unresolved threads]
gate() {
    local out="$1" since="$2" cr="$3" att="${4:-attested}" run="${5:-none}" threads="${6:-0}" ready=null
    [[ "$since" == never ]] || ready=$(($(date +%s) - since))
    jq -n --arg head "$HEAD" --argjson ready "$ready" --arg cr "$cr" --arg att "$att" \
          --arg run "$run" --argjson threads "$threads" '
      def row($n; $status): {__typename: "CheckRun", id: $n, name: $n, status: $status, detailsUrl: "u",
        conclusion: (if $status == "COMPLETED" then "SUCCESS" else null end), startedAt: "2026-12-26T17:30:00Z"};
      ([row("CI"; "COMPLETED")] + (if $run == "none" then [] else [row("CodeRabbit"; if $run == "ended" then "COMPLETED" else "IN_PROGRESS" end)] end)) as $rows
      | {data: {viewer: {login: "me"}, repository: {
          nameWithOwner: "o/r", viewerPermission: "ADMIN",
          mergeCommitAllowed: true, rebaseMergeAllowed: false, squashMergeAllowed: false,
          pullRequest: {
            number: 183, title: "t", state: "OPEN", isDraft: false, mergeable: "MERGEABLE",
            mergeStateStatus: "CLEAN", reviewDecision: null,
            author: {login: "me", __typename: "User"}, isCrossRepository: false,
            baseRefName: "main", headRefName: "f", headRefOid: $head,
            readyEvents: {nodes: (if $ready == null then [] else [{createdAt: ($ready | todateiso8601)}] end)},
            comments: {nodes: (
              (if $cr == "-" then [] else [{author: {login: "coderabbitai", __typename: "Bot"}, url: "u1", body: $cr,
                createdAt: "2026-12-26T17:29:42Z"}] end)
              + (if $att == "attested" then [{author: {login: "me", __typename: "User"}, url: "u2",
                body: "Self-review: \($head)", createdAt: "2026-12-26T17:37:35Z"}] else [] end))},
            reviews: {nodes: []}, reviewRequests: {nodes: []},
            reviewThreads: {nodes: [range($threads) | {id: "t\(.)", isResolved: false, isOutdated: false,
              comments: {totalCount: 1, nodes: [{databaseId: ., author: {login: "coderabbitai"}, path: "f"}]}}]},
            allCommits: {nodes: [{commit: {oid: $head, signature: {isValid: true}}}]},
            commits: {nodes: [{commit: {oid: $head, committedDate: "2026-12-26T17:28:14Z",
              statusCheckRollup: {state: "SUCCESS", contexts: {pageInfo: {hasNextPage: false}, nodes: $rows}}}}]}
          }}}}' > "$STUB_DIR/$out"
}

reset() { rm -f "$STUB_DIR"/gate* "$STUB_DIR/sleep.log"; : > "$STUB_DIR/calls.log"; }
run() { (cd "$STUB_DIR" && PATH="$STUB_DIR:$PATH" bash "$SCRIPTS/pr-merge.sh" -R o/r 183 "$@" 2>"$STUB_DIR/err"); }
merges() { grep -c '^pr merge$' "$STUB_DIR/calls.log"; }
sleeps() { if [[ -f "$STUB_DIR/sleep.log" ]]; then tr '\n' ' ' < "$STUB_DIR/sleep.log" | sed 's/ $//'; fi; }
notes() { grep -c 'CodeRabbit has no result' "$STUB_DIR/err"; }

echo "case 1: #183 — ready 14 s ago, no review yet: waits, sees the findings, merges nothing"
reset
gate gate.1.json 14 "$CR_DRAFT" open
gate gate.2.json 14 "$CR_DRAFT"
gate gate.3.json 34 "$CR_RUNNING" attested running
gate gate.json 280 "$CR_CLEAN" attested ended 3
run --self-reviewed --match-head "$HEAD" --wait >/dev/null; rc=$?
err=$(cat "$STUB_DIR/err")
exits 1
check "nothing merged" "0" "$(merges)"
says  "says what it waits for" "waiting on o/r#183 — wait: marked ready at" "$err"
says  "then waits for the running review" "check(s) still running" "$err"
says  "names the findings" "not merging o/r#183 — resolve-threads" "$err"

echo "case 2: the review ends without findings — merges after it"
reset
gate gate.1.json 14 "$CR_DRAFT"
gate gate.2.json 34 "$CR_RUNNING" attested running
gate gate.json 280 "$CR_CLEAN" attested ended
run --wait >/dev/null; rc=$?
exits 0
check "one wait for the start, one for the review" "20 20" "$(sleeps)"
check "merged once" "1" "$(merges)"

# CodeRabbit edits its comment one second before its check run starts.
echo "case 3: the comment says in progress, the check run does not exist yet — waits"
reset
gate gate.1.json 15 "$CR_RUNNING"
gate gate.json 280 "$CR_CLEAN" attested ended
run --wait >/dev/null; rc=$?
exits 0
check "waited once" "20" "$(sleeps)"

echo "case 3b: only an earlier head has a result, named as a short SHA — waits"
reset
gate gate.1.json 14 "$CR_SHORT"
gate gate.json 280 "$CR_CLEAN" attested ended
run --wait >/dev/null; rc=$?
exits 0
check "waited once" "20" "$(sleeps)"

echo "case 4: a review in flight long after ready — waits for its check run as before"
reset
gate gate.1.json 3600 "$CR_RUNNING" attested running
gate gate.json 3600 "$CR_CLEAN" attested ended
run --wait >/dev/null; rc=$?
exits 0
check "waited once" "20" "$(sleeps)"
check "no word about a start" "0" "$(notes)"

at_once() { # at_once <name>: --wait merges on the first read
    local name="$1"
    run --wait >/dev/null; rc=$?
    check "$name: exits 0" "0" "$rc"
    check "$name: no wait" "" "$(sleeps)"
    check "$name: merged once" "1" "$(merges)"
    check "$name: no word about a start" "0" "$(notes)"
}
echo "case 5: nothing to wait for — merges at once"
reset; gate gate.json 3600 "$CR_DRAFT";    at_once "ready an hour ago"
reset; gate gate.json never "$CR_DRAFT";   at_once "never a draft"
reset; gate gate.json 14 -;                at_once "no CodeRabbit"
reset; gate gate.json 14 "$CR_LIMITED";    at_once "rate-limited"
reset; gate gate.json 14 "$CR_SUMMARY";    at_once "summary-only"
reset; gate gate.json 14 "$CR_CLEAN";      at_once "reviewed clean"

echo "case 6: CodeRabbit never starts — the limit ends the wait, then merges"
reset
gate gate.json 14 "$CR_DRAFT"
PR_MERGE_CODERABBIT_START_MAX=20 run --wait --interval 1 --max-wait 30 >/dev/null; rc=$?
exits 0
check "waited" "true" "$([[ -n "$(sleeps)" ]] && echo true || echo false)"
check "merged once" "1" "$(merges)"

echo "case 7: a local clock behind GitHub's does not lengthen the wait"
reset
gate gate.json -3600 "$CR_DRAFT"
PR_MERGE_CODERABBIT_START_MAX=3 run --wait --interval 1 --max-wait 15 >/dev/null; rc=$?
exits 0
check "merged once" "1" "$(merges)"

echo "case 7b: the draft state ends while the call already waits — still holds the merge"
# The date in the future keeps the clock out of it: only the time since the
# first read of this date counts.
reset
for n in 1 2 3 4; do gate "gate.$n.json" 3600 "$CR_RUNNING" attested running; done
for n in 5 6; do gate "gate.$n.json" -60 "$CR_DRAFT"; done
gate gate.json -60 "$CR_CLEAN" attested ended
PR_MERGE_CODERABBIT_START_MAX=4 run --wait --interval 1 --max-wait 60 >/dev/null; rc=$?
exits 0
check "read the gate until the review was there" "7" "$(wc -l < "$STUB_DIR/gate.log" | tr -d ' ')"
check "merged once" "1" "$(merges)"

echo "case 7c: a long --interval does not lengthen the hold"
reset
gate gate.json 14 "$CR_DRAFT"
PR_MERGE_CODERABBIT_START_MAX=20 run --wait --interval 600 --max-wait 3600 >/dev/null; rc=$?
exits 0
check "no sleep longer than what is left of the hold" "true" "$([[ "$(sleeps | tr ' ' '\n' | sort -n | tail -1)" -le 6 ]] && echo true || echo false)"
check "merged once" "1" "$(merges)"

echo "case 7d: a failed read during the hold — goes back to the --interval"
reset
gate gate.1.json 19 "$CR_DRAFT"
for n in 2 3; do echo 'not json' > "$STUB_DIR/gate.$n.json"; done
gate gate.json 280 "$CR_CLEAN" attested ended
PR_MERGE_CODERABBIT_START_MAX=30 run --wait --interval 50 --max-wait 3600 >/dev/null; rc=$?
exits 0
check "the interval after each failed read" "50 50" "$(sleeps | cut -d' ' -f2-3)"
check "merged once" "1" "$(merges)"

echo "case 8: without --wait — merges as before and says once why that can be too early"
reset
gate gate.1.json 14 "$CR_DRAFT" open
gate gate.json 14 "$CR_DRAFT"
run --self-reviewed >/dev/null; rc=$?
exits 0
check "merged once" "1" "$(merges)"
check "no wait" "" "$(sleeps)"
check "one line" "1" "$(notes)"
says  "names the way to wait" "--wait holds the merge" "$(cat "$STUB_DIR/err")"

echo "case 9: --wait --dry-run waits for nothing"
reset
gate gate.json 14 "$CR_DRAFT"
out=$(run --wait --dry-run); rc=$?
exits 0
says  "prints the command" "gh pr merge 183" "$out"
check "no wait" "" "$(sleeps)"
check "nothing merged" "0" "$(merges)"

echo "case 10: coderabbit_due_since names the end of the draft state, and is null for a draft"
due() { (cd "$STUB_DIR" && PATH="$STUB_DIR:$PATH" bash "$SCRIPTS/pr-status.sh" -R o/r 183 --json) | jq -r .coderabbit_due_since; }
reset
gate gate.json 14 "$CR_DRAFT"
ready=$(jq -r '.data.repository.pullRequest.readyEvents.nodes[0].createdAt' "$STUB_DIR/gate.json")
check "ready" "$ready" "$(due)"
jq '.data.repository.pullRequest.isDraft = true' "$STUB_DIR/gate.json" > "$STUB_DIR/gate.1.json"
rm -f "$STUB_DIR/gate.log"
check "draft again" "null" "$(due)"

exit $fail
