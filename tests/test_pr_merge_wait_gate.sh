#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test for #496: pr-merge.sh --wait must wait on a waiting gate step.
#
# With --wait, pr-merge.sh used to exit 1 at once whenever pr-status.sh answered
# a waiting step: an entry already in the merge queue, a bot review in flight,
# a non-required check still running. The refusal ran before the wait. Now a
# waiting step is re-read every --interval seconds until it answers merge (then
# merge), the PR is already queued (then the queue wait, without enqueueing
# again), or another step (exit 1), all within --max-wait.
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
    if [ "$2" = "$3" ]; then
        echo "  ok   $1"
    else
        echo "  FAIL $1: expected '$2', got '$3'"
        fail=1
    fi
}
says() { # says <name> <pattern> <haystack>
    case "$3" in
        *"$2"*) echo "  ok   $1" ;;
        *)      echo "  FAIL $1: output does not contain '$2'"; fail=1 ;;
    esac
}
says_not() { # says_not <name> <pattern> <haystack>
    case "$3" in
        *"$2"*) echo "  FAIL $1: output wrongly contains '$2'"; fail=1 ;;
        *)      echo "  ok   $1" ;;
    esac
}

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
    local extra='"x": 0'
    [ -z "${7:-}" ] || extra="$7"
    cat > "$STUB_DIR/$1" <<JSON
{
  "repo": "o/r", "number": 745, "state": "${6:-OPEN}",
  "queue_active": ${4:-false}, "queue_entry": ${5:-null},
  "merge_methods": ["merge", "rebase"], "cross_repository": false,
  "author": "me", "headOid": "499b3ea8deadbeef", $extra,
  "next": {"action": "$2", "why": "$3", "method": "--merge"}
}
JSON
}
#   pr <file> <state> <isInMergeQueue>
pr() {
    cat > "$STUB_DIR/$1" <<JSON
{"data":{"repository":{"pullRequest":{"state":"$2","headRefOid":"499b3ea8deadbeef","isInMergeQueue":$3,"autoMergeRequest":null}}}}
JSON
}

run() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 745 "$@" 2>"$STUB_DIR/err"; }
gate_reads() { if [ -f "$STUB_DIR/json.log" ]; then wc -l < "$STUB_DIR/json.log" | tr -d ' '; else echo 0; fi; }
sleeps() { if [ -f "$STUB_DIR/sleep.log" ]; then tr '\n' ' ' < "$STUB_DIR/sleep.log" | sed 's/ $//'; fi; }
merges() { grep -c '^pr merge$' "$STUB_DIR/calls.log"; }
calls() { tr '\n' ' ' < "$STUB_DIR/calls.log" | sed 's/ $//'; }

QWHY='already in the merge queue at position 1 (AWAITING_CHECKS) — the queue merges it once its own checks pass'
QENTRY='{"position": 1, "state": "AWAITING_CHECKS", "eta": null}'
RWHY='Copilot review already requested for 499b3ea8 and not delivered yet — waiting, not re-requesting'
UWHY='UNSTABLE while 1 non-required check(s) have not finished'

# The issue's first reproduction: the entry was queued before this call.
echo "case 1: already queued + --wait — waits for the entry, reports merged, never enqueues"
reset
st status.json wait "$QWHY" true "$QENTRY"
pr graphql.1.json OPEN true
pr graphql.2.json MERGED false
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
says  "reports merged" "745 merged (through the merge queue)" "$out"
says  "says it does not enqueue again" "already in the merge queue — waiting for it, not enqueueing again" "$(cat "$STUB_DIR/err")"
check "no gh pr merge, no dependent query" "api graphql api graphql" "$(calls)"
check "one gate read" "1" "$(gate_reads)"
check "one sleep between the two queue reads" "20" "$(sleeps)"

echo "case 2: already queued without --wait — unchanged: exit 1 at once"
reset
st status.json wait "$QWHY" true "$QENTRY"
run >/dev/null; rc=$?
check "exit code" "1" "$rc"
check "no gh calls" "" "$(calls)"
says  "names the gate" "not merging o/r#745 — wait: already in the merge queue" "$(cat "$STUB_DIR/err")"

# The issue's second reproduction: a bot review in flight.
echo "case 3: await-review turns into merge on the third read — merges once, exit 0"
reset
st status.1.json await-review "$RWHY"
st status.2.json await-review "$RWHY"
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main"'
pr graphql.json MERGED false
out=$(run --wait); rc=$?
err=$(cat "$STUB_DIR/err")
check "exit code" "0" "$rc"
says  "reports merged" "745 merged (--merge)" "$out"
check "three gate reads" "3" "$(gate_reads)"
check "slept twice" "20 20" "$(sleeps)"
check "merged once" "1" "$(merges)"
says  "logs the waiting step" "waiting on o/r#745 — await-review: $RWHY" "$err"

# The issue's third reproduction: a non-required check still running, on a
# merge-queue repository, so the merge enqueues and the queue wait follows.
echo "case 4: UNSTABLE wait turns into merge, enqueued, merged through the queue"
reset
st status.1.json wait "$UWHY" true
st status.json merge clean true null OPEN '"head": "feature/x", "base": "main"'
pr graphql.1.json OPEN true
pr graphql.2.json OPEN true
pr graphql.3.json MERGED false
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
says  "reports merged through the queue" "745 merged (--merge, through the merge queue)" "$out"
check "merged once" "1" "$(merges)"

echo "case 5: wait turns into another step — exit 1, nothing merged"
reset
st status.1.json wait "$UWHY"
st status.json fix-ci "required check(s) failing: build"
out=$(run --wait); rc=$?
err=$(cat "$STUB_DIR/err")
check "exit code" "1" "$rc"
says  "names the new step" "not merging o/r#745 — fix-ci: required check(s) failing: build" "$err"
check "two gate reads" "2" "$(gate_reads)"
check "nothing merged" "0" "$(merges)"
check "no gh calls" "" "$(calls)"

# Time over on a waiting step is no refusal: exit 75, so that the caller can
# tell it from a shut gate (exit 1) without reading the text.
echo "case 6: still waiting when --max-wait runs out — exit 75, bounded, nothing merged"
reset
st status.json await-review "$RWHY"
out=$(run --wait --interval 20 --max-wait 50); rc=$?
err=$(cat "$STUB_DIR/err")
check "exit code" "75" "$rc"
check "sleeps 20 20 10" "20 20 10" "$(sleeps)"
check "four gate reads" "4" "$(gate_reads)"
check "nothing merged" "0" "$(merges)"
says  "names the timeout" "still await-review: $RWHY after 50s" "$err"
check "logs an unchanged step once" "1" "$(grep -c 'waiting on' "$STUB_DIR/err")"
says  "says that it is no refusal" "time over, not a refusal" "$err"
says  "names the head for the next call" "run the same command again with --match-head 499b3ea8deadbeef" "$err"

for step in wait await-checks await-capacity; do
  echo "case 6b: time over on $step — exit 75"
  reset
  st status.json "$step" "$UWHY"
  out=$(run --wait --interval 20 --max-wait 20); rc=$?
  check "exit code" "75" "$rc"
  check "nothing merged" "0" "$(merges)"
done

echo "case 6b2: checks that never reported — the command of the gate is printed"
reset
st status.json await-checks "required check(s) never reported"
sed -i 's/{"action":/{"cmd": "gh pr close 745 \&\& gh pr reopen 745", "action":/' "$STUB_DIR/status.json"
out=$(run --wait --interval 20 --max-wait 20); rc=$?
check "exit code" "75" "$rc"
says  "names the action" "  action: gh pr close 745 && gh pr reopen 745" "$(cat "$STUB_DIR/err")"

echo "case 6b3: a team can still answer — its command is conditional and not printed"
reset
st status.json await-review "Wait for the team, or withdraw the request when nobody is expected to answer it"
sed -i 's/{"action":/{"cmd": "gh api -X DELETE x", "action":/' "$STUB_DIR/status.json"
out=$(run --wait --interval 20 --max-wait 20); rc=$?
check "exit code" "75" "$rc"
check "no action line" "0" "$(grep -c '^  action: ' "$STUB_DIR/err")"

echo "case 6c: a waiting step without --wait — exit 1 at once, no time was over"
reset
st status.json await-capacity "$UWHY"
out=$(run); rc=$?
check "exit code" "1" "$rc"
check "ends at once" "" "$(sleeps)"

echo "case 6d: the step turns into a refusal at the last read — exit 1, not 75"
reset
st status.1.json wait "$UWHY"
st status.json fix-ci "required check(s) failing: build"
out=$(run --wait --interval 20 --max-wait 20); rc=$?
check "exit code" "1" "$rc"

# One budget for both waits: 20 s for the gate, 20 s in the queue, then out.
echo "case 7: --max-wait covers the gate wait and the queue wait together"
reset
st status.1.json wait "$UWHY" true
st status.json merge clean true null OPEN '"head": "feature/x", "base": "main"'
pr graphql.json OPEN true
out=$(run --wait --interval 20 --max-wait 40); rc=$?
check "exit code" "75" "$rc"
check "sleeps 20 (gate) 20 (queue)" "20 20" "$(sleeps)"
says  "names the timeout" "still in the merge queue after 40s" "$(cat "$STUB_DIR/err")"

echo "case 8: a failed gate read in between is not an outcome"
reset
st status.1.json wait "$UWHY"
touch "$STUB_DIR/status.2.fail"
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main"'
pr graphql.json MERGED false
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
check "merged once" "1" "$(merges)"

RULES='could not read repos/o/r/rules/branches/main'
echo "case 8b: rules-unavailable between two reads is a failed read, not an outcome"
reset
st status.1.json wait "$UWHY"
st status.2.json rules-unavailable "$RULES"
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main"'
pr graphql.json MERGED false
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
check "merged once" "1" "$(merges)"

echo "case 8c: rules-unavailable on the first read — read again too"
reset
st status.1.json rules-unavailable "$RULES"
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main"'
pr graphql.json MERGED false
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
check "merged once" "1" "$(merges)"

echo "case 8d: rules-unavailable five times in a row — exit 1, and it says so"
reset
st status.1.json wait "$UWHY"
st status.json rules-unavailable "$RULES"
out=$(run --wait --interval 20 --max-wait 3600); rc=$?
check "exit code" "1" "$rc"
check "one waiting read and five failed ones" "6" "$(grep -c . "$STUB_DIR/json.log")"
check "nothing merged" "0" "$(merges)"
says  "names the step" "rules-unavailable: $RULES" "$(cat "$STUB_DIR/err")"

echo "case 8e: a good read in between starts the count again"
reset
for n in 1 2 3 4 6 7 8 9; do st "status.$n.json" rules-unavailable "$RULES"; done
st status.5.json wait "$UWHY"
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main"'
pr graphql.json MERGED false
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
check "merged once" "1" "$(merges)"

echo "case 8f: rules-unavailable without --wait — exit 1 at once"
reset
st status.json rules-unavailable "$RULES"
out=$(run); rc=$?
check "exit code" "1" "$rc"
check "no sleep" "" "$(sleeps)"

echo "case 9: the last gate read failed when the wait ran out — exit 2, unknown"
reset
st status.1.json wait "$UWHY"
touch "$STUB_DIR/status.2.fail"
out=$(run --wait --interval 20 --max-wait 20); rc=$?
check "exit code" "2" "$rc"
says  "says the read failed" "the last read of the gate failed" "$(cat "$STUB_DIR/err")"
check "nothing merged" "0" "$(merges)"

echo "case 10: merged by someone else while waiting — exit 0, nothing merged by this call"
reset
st status.1.json await-review "$RWHY"
st status.json none "PR is MERGED" false null MERGED
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
says  "says so" "745 merged while waiting for the gate (not by this call)" "$out"
check "nothing merged" "0" "$(merges)"

echo "case 11: enqueued by auto-merge while waiting — goes to the queue wait, no enqueue"
reset
st status.1.json wait "$UWHY" true
st status.json wait "$QWHY" true "$QENTRY"
pr graphql.json MERGED false
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
says  "reports merged through the queue" "745 merged (through the merge queue)" "$out"
check "nothing merged by this call" "0" "$(merges)"

echo "case 12: --dry-run --wait on a waiting step — reports, does not wait"
reset
st status.json await-review "$RWHY"
out=$(run --wait --dry-run); rc=$?
check "exit code" "1" "$rc"
check "no sleep" "" "$(sleeps)"
check "one gate read" "1" "$(gate_reads)"

# The attestation is posted for the head the call started on: on the first
# read, or mid-wait when request-review appears on that same head — never
# minted mid-wait for a head the operator may not have seen.
# Reproduction of lufox-digital/security-audit-skill#214: a Copilot review
# requested and not delivered (await-review), then Copilot out of quota
# (request-review, bot-review-unsatisfiable) on the same head.
echo "case 13: --self-reviewed --wait, review in flight turns into request-review on the same head — attests once, merges"
reset
st status.1.json await-review "$RWHY"
st status.2.json request-review "no review on the head"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "me", "viewer_is_author": true/' "$STUB_DIR/status.2.json"
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main", "self_review_on_head": true'
pr graphql.json MERGED false
out=$(run --wait --self-reviewed); rc=$?
err=$(cat "$STUB_DIR/err")
check "exit code" "0" "$rc"
says  "reports merged" "745 merged (--merge)" "$out"
check "attestation posted once" "1" "$(grep -c '^pr comment$' "$STUB_DIR/calls.log")"
check "merged once" "1" "$(merges)"
check "three gate reads" "3" "$(gate_reads)"
says  "announces the mid-wait attestation" "the head this call started on — attesting the self-review" "$err"
says  "announces the posting" "posted Self-review attestation for 499b3ea8dead" "$err"
says_not "no re-run advice" "Run the same command again" "$err"

# A new head ends the wait (tests/test_pr_merge_match_head.sh), except after a
# first read on which GitHub still showed the head before a push (stale_head):
# there the new head is the one the call waits for.
echo "case 13b: --self-reviewed --wait, the first read is stale and request-review appears on the pushed head — exit 1, no attestation, re-run advice"
reset
st status.1.json await-review "$RWHY"
sed -i 's/{"action":/{"stale_head": true, "pushed_head": "77aa00ffbeefcafe", "action":/' "$STUB_DIR/status.1.json"
st status.json request-review "no review on the head"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "me", "viewer_is_author": true/; s/"headOid": "499b3ea8deadbeef"/"headOid": "77aa00ffbeefcafe"/' "$STUB_DIR/status.json"
out=$(run --wait --self-reviewed); rc=$?
err=$(cat "$STUB_DIR/err")
check "exit code" "1" "$rc"
says  "names the step" "not merging o/r#745 — request-review" "$err"
check "no comment, no user lookup" "" "$(calls)"
says  "says to run the same command again" "--self-reviewed posted no attestation: request-review appeared while waiting on another head than the one this call started on, and the attestation is posted only for that start head. Run the same command again to post it for 77aa00ffbeef and merge." "$err"

echo "case 13c: as 13b, but checks never settle — the --max-wait exit keeps the re-run advice"
reset
st status.1.json await-review "$RWHY"
sed -i 's/{"action":/{"stale_head": true, "pushed_head": "77aa00ffbeefcafe", "action":/' "$STUB_DIR/status.1.json"
st status.json request-review "no review on the head"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "me", "viewer_is_author": true, "checks_settled": false/; s/"headOid": "499b3ea8deadbeef"/"headOid": "77aa00ffbeefcafe"/' "$STUB_DIR/status.json"
out=$(run --wait --self-reviewed --interval 20 --max-wait 40); rc=$?
err=$(cat "$STUB_DIR/err")
check "exit code" "1" "$rc"
says  "names the timeout" "still request-review" "$err"
check "no comment, no user lookup" "" "$(calls)"
says  "says to run the same command again" "Run the same command again to post it for 77aa00ffbeef and merge." "$err"

echo "case 14: --self-reviewed --wait, request-review the author may not satisfy appears while waiting — no re-run advice"
reset
st status.1.json await-review "$RWHY"
st status.json request-review "approval required"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "last-push-approval"/; s/"author": "me"/"author": "me", "viewer_is_author": true/' "$STUB_DIR/status.json"
out=$(run --wait --self-reviewed); rc=$?
check "exit code" "1" "$rc"
says_not "no re-run advice" "Run the same command again" "$(cat "$STUB_DIR/err")"
check "no comment, no user lookup" "" "$(calls)"

echo "case 15: --wait without --self-reviewed, request-review appears while waiting — no re-run advice"
reset
st status.1.json await-review "$RWHY"
st status.json request-review "no review on the head"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "me", "viewer_is_author": true/' "$STUB_DIR/status.json"
out=$(run --wait); rc=$?
check "exit code" "1" "$rc"
says_not "no re-run advice" "Run the same command again" "$(cat "$STUB_DIR/err")"

echo "case 16: --self-reviewed --wait on a bot-authored PR, request-review appears while waiting — no re-run advice"
reset
st status.1.json await-review "$RWHY"
st status.json request-review "no review on the head"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "renovate", "author_is_bot": true, "viewer_is_author": false/' "$STUB_DIR/status.json"
out=$(run --wait --self-reviewed); rc=$?
check "exit code" "1" "$rc"
says_not "no re-run advice" "Run the same command again" "$(cat "$STUB_DIR/err")"

echo "case 17: --self-reviewed --wait by someone other than the author — no re-run advice"
reset
st status.1.json await-review "$RWHY"
st status.json request-review "no review on the head"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "someone", "viewer_is_author": false/' "$STUB_DIR/status.json"
out=$(run --wait --self-reviewed); rc=$?
check "exit code" "1" "$rc"
says_not "no re-run advice" "Run the same command again" "$(cat "$STUB_DIR/err")"

echo "case 18: --self-reviewed --wait, the attestation is already on the head and the gate still asks for a review on the first read — no re-run advice"
reset
st status.json request-review "no review on the head"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "me", "viewer_is_author": true, "self_review_on_head": true/' "$STUB_DIR/status.json"
out=$(run --wait --self-reviewed); rc=$?
check "exit code" "1" "$rc"
says_not "no re-run advice" "Run the same command again" "$(cat "$STUB_DIR/err")"

# request-review while the checks have not settled is not the caller's step
# yet: pr-status.sh --watch holds on it for the same reason. Reproduction of
# lufox-digital/t3x-rte_ckeditor_image#1013: the attestation was posted on the
# first read, the host still demanded an approval (REVIEW_REQUIRED), and the
# approval a workflow posts after the checks pass was still to come; --wait
# exited 1 at once and the caller had to poll by hand.
SRWHY='no review on the current head (499b3ea8) — do not merge unreviewed. Copilot is OUT OF REVIEW QUOTA'

echo "case 19: request-review while checks are not settled — keeps waiting, merges when the gate turns to merge"
reset
st status.1.json request-review "$SRWHY" false null OPEN '"checks_settled": false'
st status.2.json request-review "$SRWHY" false null OPEN '"checks_settled": false'
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main", "checks_settled": true'
pr graphql.json MERGED false
out=$(run --wait); rc=$?
err=$(cat "$STUB_DIR/err")
check "exit code" "0" "$rc"
says  "reports merged" "745 merged (--merge)" "$out"
check "three gate reads" "3" "$(gate_reads)"
check "slept twice" "20 20" "$(sleeps)"
check "merged once" "1" "$(merges)"
says  "logs the waiting step" "waiting on o/r#745 — request-review: $SRWHY" "$err"

echo "case 19b: #1013 — --self-reviewed --wait attests on the first read, then waits out the checks and merges"
reset
st status.1.json request-review "$SRWHY" false null OPEN '"checks_settled": false, "viewer_is_author": true'
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/' "$STUB_DIR/status.1.json"
st status.2.json request-review "$SRWHY" false null OPEN '"checks_settled": false, "viewer_is_author": true, "self_review_on_head": true'
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/' "$STUB_DIR/status.2.json"
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main", "checks_settled": true, "self_review_on_head": true'
pr graphql.json MERGED false
out=$(run --wait --self-reviewed); rc=$?
err=$(cat "$STUB_DIR/err")
check "exit code" "0" "$rc"
says  "reports merged" "745 merged (--merge)" "$out"
check "attestation posted once" "1" "$(grep -c '^pr comment$' "$STUB_DIR/calls.log")"
check "merged once" "1" "$(merges)"
check "three gate reads" "3" "$(gate_reads)"

echo "case 19c: #530 — as 19b under REVIEW_REQUIRED: no attestation, waits for the approval, merges"
# The host demanded an approval, which the attestation cannot supply, so
# nothing is posted; the workflow approval lands after the checks and the
# wait merges on it.
reset
st status.1.json request-review "$SRWHY" false null OPEN '"checks_settled": false, "viewer_is_author": true, "reviewDecision": "REVIEW_REQUIRED"'
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/' "$STUB_DIR/status.1.json"
cp "$STUB_DIR/status.1.json" "$STUB_DIR/status.2.json"
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main", "checks_settled": true, "reviewDecision": "APPROVED"'
pr graphql.json MERGED false
out=$(run --wait --self-reviewed); rc=$?
err=$(cat "$STUB_DIR/err")
check "exit code" "0" "$rc"
says  "reports merged" "745 merged (--merge)" "$out"
check "no attestation posted" "0" "$(grep -c '^pr comment$' "$STUB_DIR/calls.log")"
check "merged once" "1" "$(merges)"
says  "names the missing approval" "posted no attestation: a host approval is missing on o/r#745" "$err"

echo "case 19d: #530 — request-review on a new head under REVIEW_REQUIRED — no re-run advice"
reset
st status.1.json await-review "$RWHY"
sed -i 's/{"action":/{"stale_head": true, "pushed_head": "77aa00ffbeefcafe", "action":/' "$STUB_DIR/status.1.json"
st status.json request-review "no review on the head"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "me", "viewer_is_author": true, "reviewDecision": "REVIEW_REQUIRED"/; s/"headOid": "499b3ea8deadbeef"/"headOid": "77aa00ffbeefcafe"/' "$STUB_DIR/status.json"
out=$(run --wait --self-reviewed); rc=$?
check "exit code" "1" "$rc"
says_not "no re-run advice" "Run the same command again" "$(cat "$STUB_DIR/err")"

echo "case 20: request-review with the checks settled — exit 1 at once, as before"
reset
st status.json request-review "$SRWHY" false null OPEN '"checks_settled": true'
out=$(run --wait); rc=$?
check "exit code" "1" "$rc"
check "one gate read" "1" "$(gate_reads)"
check "no sleep" "" "$(sleeps)"
check "nothing merged" "0" "$(merges)"
says  "names the step" "not merging o/r#745 — request-review: $SRWHY" "$(cat "$STUB_DIR/err")"

echo "case 20b: request-review held while checks run, still request-review once they settle — exit 1"
reset
st status.1.json request-review "$SRWHY" false null OPEN '"checks_settled": false'
st status.json request-review "$SRWHY" false null OPEN '"checks_settled": true'
out=$(run --wait); rc=$?
check "exit code" "1" "$rc"
check "two gate reads" "2" "$(gate_reads)"
check "slept once" "20" "$(sleeps)"
check "nothing merged" "0" "$(merges)"
says  "names the step" "not merging o/r#745 — request-review: $SRWHY" "$(cat "$STUB_DIR/err")"

echo "case 20c: request-review while checks never settle — bounded by --max-wait, exit 1"
reset
st status.json request-review "$SRWHY" false null OPEN '"checks_settled": false'
out=$(run --wait --interval 20 --max-wait 50); rc=$?
check "exit code" "1" "$rc"
check "sleeps 20 20 10" "20 20 10" "$(sleeps)"
check "nothing merged" "0" "$(merges)"
says  "names the timeout" "still request-review: $SRWHY after 50s" "$(cat "$STUB_DIR/err")"

echo "case 20d: --dry-run --wait on request-review with unsettled checks — reports, does not wait"
reset
st status.json request-review "$SRWHY" false null OPEN '"checks_settled": false'
out=$(run --wait --dry-run); rc=$?
check "exit code" "1" "$rc"
check "no sleep" "" "$(sleeps)"

echo "case 21: a resolved thread missing its reply must never arm auto-merge"
reset
st status.json address-comments 'reply in thread1' false null OPEN '"checks_settled": true'
out=$(run --wait --self-reviewed); rc=$?
check "stop for a reply" "1" "$rc"
check "no merge or enqueue request" "0" "$(merges)"
check "no self-review attestation" "0" "$(grep -c '^pr comment' "$STUB_DIR/calls.log" || :)"

# A green check with a failure annotation closes the merge for good, so the wait
# for the other checks would only delay the refusal.
SONAR='"checks": {"passed_with_failure": [{"name": "SonarCloud Code Analysis", "message": "Define a constant", "url": null}]}'

echo "case 22: a green check gets a failure annotation while others run — exit 2 at once"
reset
st status.1.json wait "$UWHY"
st status.json wait "$UWHY" false null OPEN "$SONAR"
out=$(run --wait); rc=$?
check "exit code" "2" "$rc"
check "two gate reads" "2" "$(gate_reads)"
check "slept once" "20" "$(sleeps)"
check "nothing merged" "0" "$(merges)"
says  "names the check" "SonarCloud Code Analysis: Define a constant" "$(cat "$STUB_DIR/err")"

echo "case 22b: the annotation is there at the first read — exit 2 without a sleep"
reset
st status.json wait "$UWHY" false null OPEN "$SONAR"
out=$(run --wait); rc=$?
check "exit code" "2" "$rc"
check "no sleep" "" "$(sleeps)"

echo "case 22c: --accept-step-failures waits on and merges"
reset
st status.1.json wait "$UWHY" false null OPEN "$SONAR"
st status.json merge clean false null OPEN "$SONAR"', "head": "feature/x", "base": "main"'
pr graphql.json MERGED false
out=$(run --wait --accept-step-failures); rc=$?
check "exit code" "0" "$rc"
check "merged once" "1" "$(merges)"

echo "case 22d: an entry that is already queued is waited for, annotation or not"
reset
st status.json wait "$QWHY" true "$QENTRY" OPEN "$SONAR"
pr graphql.json MERGED false
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
says  "reports merged" "745 merged (through the merge queue)" "$out"

# Right after a push that fixes the finding, GitHub can still show the old head
# with its annotation. The call is for the pushed head, so it waits for that.
echo "case 22e: the annotation belongs to the head before the push — waits, then merges"
reset
st status.1.json wait "$UWHY" false null OPEN "$SONAR"
sed -i 's/{"action":/{"stale_head": true, "pushed_head": "77aa00ffbeefcafe", "action":/' "$STUB_DIR/status.1.json"
st status.2.json wait "$UWHY" false null OPEN "$SONAR"
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main"'
sed -i 's/"headOid": "499b3ea8deadbeef"/"headOid": "77aa00ffbeefcafe"/' "$STUB_DIR/status.json"
pr graphql.json MERGED false
sed -i 's/499b3ea8deadbeef/77aa00ffbeefcafe/' "$STUB_DIR/graphql.json"
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
check "merged once" "1" "$(merges)"

# The attestation is a permanent comment, so a call that will refuse posts none.
echo "case 22f: --self-reviewed on an annotated check, first read — exit 2, no attestation"
reset
st status.json request-review "no review on the head" false null OPEN "$SONAR"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "me", "viewer_is_author": true/' "$STUB_DIR/status.json"
out=$(run --self-reviewed); rc=$?
check "exit code" "2" "$rc"
check "no attestation" "0" "$(grep -c '^pr comment$' "$STUB_DIR/calls.log")"
says  "names the check" "SonarCloud Code Analysis: Define a constant" "$(cat "$STUB_DIR/err")"

echo "case 22g: as 22f, request-review and the annotation appear while waiting — exit 2, no attestation"
reset
st status.1.json await-review "$RWHY"
st status.json request-review "no review on the head" false null OPEN "$SONAR"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "me", "viewer_is_author": true/' "$STUB_DIR/status.json"
out=$(run --wait --self-reviewed); rc=$?
check "exit code" "2" "$rc"
check "no attestation" "0" "$(grep -c '^pr comment$' "$STUB_DIR/calls.log")"

echo "case 22h: --accept-step-failures attests as before"
reset
st status.1.json request-review "no review on the head" false null OPEN "$SONAR"
sed -i 's/"method": "--merge"/"method": "--merge", "reason": "bot-review-unsatisfiable"/; s/"author": "me"/"author": "me", "viewer_is_author": true/' "$STUB_DIR/status.1.json"
st status.json merge clean false null OPEN '"head": "feature/x", "base": "main", "self_review_on_head": true, '"$SONAR"
pr graphql.json MERGED false
out=$(run --self-reviewed --accept-step-failures); rc=$?
check "exit code" "0" "$rc"
check "attestation posted once" "1" "$(grep -c '^pr comment$' "$STUB_DIR/calls.log")"
check "merged once" "1" "$(merges)"

# Seven waits at once each ended at their own --max-wait, while pr-sweep.sh
# drives a list in one process (t3x-cowriter#350 and six more, 2026-12-26).
# The second wait is a real process: it reports over one FIFO that it runs, and
# reads the other one until the case is over.
mkdir "$STUB_DIR/other"
mkfifo "$STUB_DIR/ready" "$STUB_DIR/hold"
printf 'echo > "%s"\nread -r _ < "%s"\n' "$STUB_DIR/ready" "$STUB_DIR/hold" > "$STUB_DIR/other/pr-merge.sh"
wait_then_merge() {
    reset
    st status.1.json wait "$UWHY"
    st status.json merge clean false null OPEN '"head": "feature/x", "base": "main"'
    pr graphql.json MERGED false
}

echo "case 23: another --wait of the same program runs — one line names pr-sweep.sh"
wait_then_merge
( bash "$STUB_DIR/other/pr-merge.sh" -R o/r 746 --wait; : ) &
read -r _ < "$STUB_DIR/ready"
out=$(run --wait); rc=$?
echo > "$STUB_DIR/hold"; wait
check "exit code" "0" "$rc"
says  "counts the other wait" "1 other pr-merge.sh --wait" "$(cat "$STUB_DIR/err")"
check "names pr-sweep.sh once" "1" "$(grep -c 'pr-sweep\.sh' "$STUB_DIR/err")"

echo "case 23b: a --wait that another program started — no line"
wait_then_merge
( bash "$STUB_DIR/other/pr-merge.sh" -R o/r 746 --wait & )
read -r _ < "$STUB_DIR/ready"
out=$(run --wait); rc=$?
echo > "$STUB_DIR/hold"
check "exit code" "0" "$rc"
check "no line" "0" "$(grep -c 'pr-sweep\.sh' "$STUB_DIR/err")"

echo "case 23c: the other call of the same program has no --wait — no line"
wait_then_merge
( bash "$STUB_DIR/other/pr-merge.sh" -R o/r 746; : ) &
read -r _ < "$STUB_DIR/ready"
out=$(run --wait); rc=$?
echo > "$STUB_DIR/hold"; wait
check "exit code" "0" "$rc"
check "no line" "0" "$(grep -c 'pr-sweep\.sh' "$STUB_DIR/err")"

# A shell started with -c shows its whole command text in ps, and so does each
# subshell of it, for example the reading side of a pipe behind the call.
echo "case 23d: a subshell of the shell around a call shows the same words — no line"
wait_then_merge
bash -o pipefail -c "( echo > '$STUB_DIR/ready'; read -r _ < '$STUB_DIR/hold' ); : pr-merge.sh -R o/r 745 --wait" &
read -r _ < "$STUB_DIR/ready"
out=$(run --wait); rc=$?
echo > "$STUB_DIR/hold"; wait
check "exit code" "0" "$rc"
check "no line" "0" "$(grep -c 'pr-sweep\.sh' "$STUB_DIR/err")"

# In a container the call can be process 1. Its parent is not in the table then,
# and its own subshell has the same unknown grandparent.
echo "case 23e: the parent of the call is not listed — no line"
wait_then_merge
cat > "$STUB_DIR/ps" <<STUB
#!/usr/bin/env bash
me=\$(PATH="${PATH}" ps -o ppid= -p "\$PPID" | tr -d ' ')
printf '%s 0 bash /s/pr-merge.sh -R o/r 745 --wait\n%s %s bash /s/pr-merge.sh -R o/r 745 --wait\n' "\$me" "\$PPID" "\$me"
STUB
chmod +x "$STUB_DIR/ps"
out=$(run --wait); rc=$?
rm "$STUB_DIR/ps"
check "exit code" "0" "$rc"
check "no line" "0" "$(grep -c 'pr-sweep\.sh' "$STUB_DIR/err")"

echo "case 23f: no other call — no line about this call itself"
wait_then_merge
out=$(run --wait); rc=$?
check "exit code" "0" "$rc"
check "no line" "0" "$(grep -c 'pr-sweep\.sh' "$STUB_DIR/err")"

if [ "$fail" -eq 0 ]; then
    echo "all pass"
else
    echo "FAILURES"
    exit 1
fi
