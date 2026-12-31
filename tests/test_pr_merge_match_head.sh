#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: pr-merge.sh --match-head merges only the named head.
#
# pr-sweep.sh reads the gate and then calls pr-merge.sh, which reads it again.
# A push between the two reads would be merged without a review whenever the
# gate answers merge for the new head as well. The flag refuses another head
# on the read that answered merge and hands the SHA to GitHub for a push that
# lands after it.
#
# Runs pr-merge.sh against a stubbed gh, pr-status.sh and sleep: no network.

set -uo pipefail

REAL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/pr-merge.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT
cp "$REAL" "$STUB_DIR/pr-merge.sh"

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

H1=1111111111111111111111111111111111111111
H2=2222222222222222222222222222222222222222
H3=3333333333333333333333333333333333333333

# st <action> <head> [state] -> one pr-status.sh --json line
st() {
    printf '{"repo":"o/r","number":7,"author":"me","viewer_is_author":true,"state":"'"${3:-OPEN}"'","queue_active":false,"merge_methods":["merge"],"head":"f","base":"main","cross_repository":false,"headOid":"%s","next":{"action":"%s","reason":"review-required","why":"x","method":"--merge"}}\n' "$2" "$1"
}

# pr-status.sh answers the lines of $STUB_DIR/seq in order, the last repeating.
cat > "$STUB_DIR/pr-status.sh" <<STUB
#!/usr/bin/env bash
i=\$(( \$(cat "$STUB_DIR/count" 2>/dev/null || echo 0) + 1 ))
echo "\$i" > "$STUB_DIR/count"
total=\$(wc -l < "$STUB_DIR/seq")
[ "\$i" -le "\$total" ] || i=\$total
head -n "\$i" "$STUB_DIR/seq" | tail -n 1
STUB
cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
if [ "\$1 \$2" = "pr merge" ]; then printf '%s\n' "\$*" >> "$STUB_DIR/merge.log"; exit "\${MERGE_RC:-0}"; fi
if [ "\$1 \$2" = "pr list" ]; then exit 0; fi
if [ "\$1 \$2" = "pr comment" ]; then printf '%s\n' "\$*" >> "$STUB_DIR/comment.log"; exit 0; fi
if [ "\$1 \$2" = "api user" ]; then echo me; exit 0; fi
# Outcome reads: queued for the first QUEUED_READS of them, then merged at MERGED_AT.
n=\$(( \$(cat "$STUB_DIR/reads" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$STUB_DIR/reads"
state=MERGED; inq=false
if [ "\$n" -le "\${QUEUED_READS:-0}" ]; then state=OPEN; inq=true; fi
printf '{"data":{"repository":{"pullRequest":{"state":"%s","headRefOid":"%s","isInMergeQueue":%s,"autoMergeRequest":null}}}}\n' "\$state" "\${MERGED_AT:-$H1}" "\$inq"
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB_DIR/sleep"
chmod +x "$STUB_DIR/pr-status.sh" "$STUB_DIR/gh" "$STUB_DIR/sleep"

run() { # run [args] -> sets OUT, RC
    : > "$STUB_DIR/merge.log"; : > "$STUB_DIR/comment.log"
    echo 0 > "$STUB_DIR/count"; echo 0 > "$STUB_DIR/reads"
    RC=0
    OUT=$(PATH="$STUB_DIR:$PATH" timeout 20 bash "$STUB_DIR/pr-merge.sh" -R o/r 7 "$@" 2>&1) || RC=$?
}

echo "case 1: another head is refused, nothing merged"
st merge $H2 > "$STUB_DIR/seq"
run --match-head $H1
check "exit 2" "2" "$RC"
check "gh pr merge not called" "" "$(cat "$STUB_DIR/merge.log")"
says "both heads named" "--match-head names $H1, but the head is $H2 (state OPEN)" "$OUT"

echo "case 2: the named head is merged, and GitHub gets the SHA"
st merge $H1 > "$STUB_DIR/seq"
run --match-head $H1
check "exit 0" "0" "$RC"
says "SHA in the merge call" "--match-head-commit $H1" "$(cat "$STUB_DIR/merge.log")"

echo "case 3: a head that moves during --wait is refused"
{ st wait $H1; st merge $H2; } > "$STUB_DIR/seq"
run --match-head $H1 --wait
check "exit 2" "2" "$RC"
check "gh pr merge not called" "" "$(cat "$STUB_DIR/merge.log")"

echo "case 4: a short SHA is a usage error"
st merge $H1 > "$STUB_DIR/seq"
run --match-head 11111111
check "exit 2" "2" "$RC"
says "asks for the full SHA" "full 40-character commit SHA" "$OUT"
check "gate not read" "0" "$(cat "$STUB_DIR/count")"

echo "case 5: without the flag a named pull request merges as before"
run
check "exit 0" "0" "$RC"
check "merge call unchanged" "pr merge 7 --repo o/r --merge --delete-branch" "$(cat "$STUB_DIR/merge.log")"

echo "case 6: no Self-review attestation is posted for another head"
st request-review $H2 > "$STUB_DIR/seq"
run --match-head $H1 --self-reviewed
check "exit 2" "2" "$RC"
check "nothing posted" "" "$(cat "$STUB_DIR/comment.log")"
{ st request-review $H1; st merge $H1; } > "$STUB_DIR/seq"
run --match-head $H1 --self-reviewed
check "the named head is attested and merged" "0" "$RC"
says "attestation for the named head" "Self-review: $H1" "$(cat "$STUB_DIR/comment.log")"

echo "case 7: merged by somebody else at another head is no success"
{ st wait $H1; st none $H2 MERGED; } > "$STUB_DIR/seq"
run --match-head $H1 --wait
check "exit 2" "2" "$RC"
says "state named" "the head is $H2 (state MERGED)" "$OUT"

echo "case 8: the merge call fails, and the pull request was merged at another head"
st merge $H1 > "$STUB_DIR/seq"
MERGE_RC=1 MERGED_AT=$H2 run --match-head $H1
check "exit 2" "2" "$RC"
says "merged head named" "reads as merged, but at head $H2" "$OUT"
MERGE_RC=1 MERGED_AT=$H1 run --match-head $H1
check "the named head is still recovered as merged" "0" "$RC"

echo "case 9: the merge call succeeds, and the read after it shows another head"
MERGED_AT=$H2 run --match-head $H1
check "exit 2" "2" "$RC"
says "merged head named" "reads as merged, but at head $H2" "$OUT"

echo "case 10: the queue merged another head while --wait stayed"
QUEUED_READS=2 MERGED_AT=$H2 run --match-head $H1 --wait
check "exit 2" "2" "$RC"
says "merged head named" "reads as merged, but at head $H2" "$OUT"
QUEUED_READS=2 MERGED_AT=$H1 run --match-head $H1 --wait
check "the named head merges out of the queue" "0" "$RC"

echo "case 11: without the flag the merged head is not compared"
MERGED_AT=$H2 run
check "exit 0" "0" "$RC"

# Without --match-head, --wait names the head of the first read itself.
echo "case 12: a push during --wait ends the call, although the gate opens for the new head"
{ st wait $H1; st wait $H1; st merge $H2; } > "$STUB_DIR/seq"
run --wait
check "exit 2" "2" "$RC"
check "gh pr merge not called" "" "$(cat "$STUB_DIR/merge.log")"
says "both heads named" "--wait started on $H1, but the head is $H2 (state OPEN)" "$OUT"
check "no read after the new head" "3" "$(cat "$STUB_DIR/count")"

echo "case 13: a push during --wait ends the call at once, also while the gate still waits"
{ st wait $H1; st wait $H2; st merge $H2; } > "$STUB_DIR/seq"
run --wait
check "exit 2" "2" "$RC"
check "stopped at the first read of the new head" "2" "$(cat "$STUB_DIR/count")"

echo "case 14: the head stays, --wait merges it, and GitHub gets the SHA"
{ st wait $H1; st merge $H1; } > "$STUB_DIR/seq"
run --wait
check "exit 0" "0" "$RC"
says "SHA in the merge call" "--match-head-commit $H1" "$(cat "$STUB_DIR/merge.log")"

echo "case 15: a push during --wait gets no Self-review attestation"
{ st wait $H1; st request-review $H2; } > "$STUB_DIR/seq"
run --wait --self-reviewed
check "exit 2" "2" "$RC"
check "nothing posted" "" "$(cat "$STUB_DIR/comment.log")"

# The first read shows the head before a push from this checkout (stale_head);
# pr-status.sh names the pushed commit.
stale() { st wait $H1 | sed 's/"next":{/"next":{"stale_head":true,"pushed_head":"'"$H2"'",/'; }
echo "case 16: GitHub still shows the head before a push — --wait binds to the pushed head"
{ stale; st wait $H1; st wait $H2; st merge $H2; } > "$STUB_DIR/seq"
MERGED_AT=$H2 run --wait
check "exit 0" "0" "$RC"
says "the pushed head in the merge call" "--match-head-commit $H2" "$(cat "$STUB_DIR/merge.log")"
{ stale; st merge $H3; } > "$STUB_DIR/seq"
run --wait
check "a push by somebody else after it: exit 2" "2" "$RC"
check "gh pr merge not called" "" "$(cat "$STUB_DIR/merge.log")"
says "the pushed head named" "--wait started on $H2, but the head is $H3" "$OUT"
# Later reads can lack stale_head, for example when git ls-remote fails.
for action in merge fix-ci request-review; do
    { stale; st "$action" $H1; } > "$STUB_DIR/seq"
    run --wait --self-reviewed --interval 20 --max-wait 40
    check "the old head answers $action: waited on, exit 75" "75" "$RC"
    check "the old head answers $action: nothing merged or posted" "" "$(cat "$STUB_DIR/merge.log" "$STUB_DIR/comment.log")"
    says "the old head answers $action: named" "GitHub still shows 11111111, the head before the push of 22222222" "$OUT"
    # --match-head with the pushed commit would refuse the head that GitHub shows.
    check "the old head answers $action: no head for the next call" "0" "$(grep -c -- 'again with --match-head' <<<"$OUT")"
    check "the old head answers $action: no command of that step" "0" "$(grep -c '^  action: ' <<<"$OUT")"
done

stale | sed 's/"next":{/"next":{"cmd":"git commit --amend",/' > "$STUB_DIR/seq"
run --wait --interval 20 --max-wait 40
check "GitHub shows the old head to the end: exit 75" "75" "$RC"
check "GitHub shows the old head to the end: no command, no head" "0" "$(grep -cE '^  action: |again with --match-head' <<<"$OUT")"

echo "case 17: the queue merged another head than the one --wait started on"
st merge $H1 > "$STUB_DIR/seq"
QUEUED_READS=2 MERGED_AT=$H2 run --wait
check "exit 2" "2" "$RC"
says "merged head named" "reads as merged, but at head $H2, while --wait started on $H1" "$OUT"

echo "case 18: a stale first read of a queued pull request is bound to the pushed head"
stale | sed 's/"next":{/"queue_entry":{"position":1},"next":{/' > "$STUB_DIR/seq"
QUEUED_READS=2 MERGED_AT=$H1 run --wait
check "the queue merged the old head: exit 2" "2" "$RC"
says "merged head named" "reads as merged, but at head $H1, while --wait started on $H2" "$OUT"
QUEUED_READS=2 MERGED_AT=$H2 run --wait
check "the pushed head merges" "0" "$RC"

if [ "$fail" -eq 0 ]; then
    echo "all pass"
else
    echo "FAILURES"
    exit 1
fi
