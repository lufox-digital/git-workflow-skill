#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# pr-merge.sh must not put a pull request into the merge queue while its head
# conflicts with the head of a pull request that is already in it.
#
# Each of the two reads as CLEAN against its base, so the gate answers merge for
# both. The queue removes the later one with the reason merge_conflict. The
# check merges the two heads with git merge-tree before the enqueue: a conflict
# is a wait, a clean result changes nothing, and a check that cannot run says so
# in one line and stops nothing.
#
# Runs pr-merge.sh against a stubbed `gh`, a stubbed pr-status.sh and real git
# repositories on the disk, so it needs no network.

set -uo pipefail

REAL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/pr-merge.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT
SCRIPT="$STUB_DIR/pr-merge.sh"
cp "$REAL" "$SCRIPT"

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
says() { # says <name> <pattern> <haystack>
    local name="$1" want="$2" text="$3"
    case "$text" in
        *"$want"*) echo "  ok   $name" ;;
        *)         echo "  FAIL $name: output does not contain '$want'"; fail=1 ;;
    esac
}
says_not() { # says_not <name> <pattern> <haystack>
    local name="$1" bad="$2" text="$3"
    case "$text" in
        *"$bad"*) echo "  FAIL $name: output wrongly contains '$bad'"; fail=1 ;;
        *)        echo "  ok   $name" ;;
    esac
}

# The repository: main, #745 (the one to merge), #12 (changes the same line of
# "shared file.txt"), #15 (changes another file), #30 (conflicts in 12 files).
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org
WORK="$STUB_DIR/work"; ORIGIN="$STUB_DIR/origin.git"; OUTSIDE="$STUB_DIR/outside"; SHALLOW="$STUB_DIR/shallow"
mkdir "$OUTSIDE" "$STUB_DIR/tmp" "$STUB_DIR/bin"
git init -q -b main "$WORK"
commit() { # commit <branch> <text> <file>...: a branch from main with <text> in the files
    local branch="$1" text="$2" f; shift 2
    git -C "$WORK" checkout -q -B "$branch" main
    for f in "$@"; do printf '%s\n' "$text" > "$WORK/$f"; done
    git -C "$WORK" add -A; git -C "$WORK" commit -q -m "$branch"
}
MANY=(); for i in 01 02 03 04 05 06 07 08 09 10 11 12; do MANY+=("many$i.txt"); done
for f in "shared file.txt" other.txt "${MANY[@]}"; do echo base > "$WORK/$f"; done
git -C "$WORK" add -A; git -C "$WORK" commit -q -m base
commit pr745 mine "shared file.txt" "${MANY[@]}"; H745=$(git -C "$WORK" rev-parse HEAD)
commit pr12 theirs "shared file.txt"; H12=$(git -C "$WORK" rev-parse HEAD)
commit pr15 theirs other.txt; H15=$(git -C "$WORK" rev-parse HEAD)
commit pr30 theirs "${MANY[@]}"; H30=$(git -C "$WORK" rev-parse HEAD)
# Two heads whose merge base lies deeper than a clone of depth 3: that clone finds
# an older common commit and reports a conflict in line.txt that does not exist.
line() {
    local text="$1"
    echo "$text" > "$WORK/line.txt"; git -C "$WORK" add -A; git -C "$WORK" commit -q --allow-empty -m "line $text"
}
git -C "$WORK" checkout -q -b line main; line 1
git -C "$WORK" branch old
line 2; git -C "$WORK" branch pr40
line 3; line 3; line 3; line 3
git -C "$WORK" checkout -q pr40; echo x > "$WORK/forty.txt"; git -C "$WORK" add -A; git -C "$WORK" commit -q -m pr40
H40=$(git -C "$WORK" rev-parse HEAD)
git -C "$WORK" checkout -q old; echo x > "$WORK/old.txt"; git -C "$WORK" add -A; git -C "$WORK" commit -q -m old
git -C "$WORK" merge -q --no-edit line; HOLD=$(git -C "$WORK" rev-parse HEAD)
git clone -q --bare "$WORK" "$ORIGIN"
git -C "$ORIGIN" config uploadpack.allowFilter true
git clone -q --depth 3 --no-single-branch "file://$ORIGIN" "$SHALLOW"
NOWHERE=0123456789012345678901234567890123456789

# git in a wrapper that logs its calls; a fetch hangs while $STUB_DIR/hang exists,
# and the fetches whose numbers stand in $STUB_DIR/fail-fetch fail.
REAL_GIT=$(command -v git)
cat > "$STUB_DIR/bin/git" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$STUB_DIR/git.log"
case " \$* " in *" fetch "*)
  [ ! -f "$STUB_DIR/hang" ] || exec /bin/sleep 30
  n=\$(grep -c ' fetch ' "$STUB_DIR/git.log")
  if [ -f "$STUB_DIR/fail-fetch" ] && grep -qx "\$n" "$STUB_DIR/fail-fetch"; then exit 128; fi ;;
esac
exec "$REAL_GIT" "\$@"
STUB

# pr-status.sh stub: the n-th --json call answers status.<n>.json, else status.json.
cat > "$STUB_DIR/pr-status.sh" <<STATUS
#!/usr/bin/env bash
echo x >> "$STUB_DIR/json.log"
n=\$(wc -l < "$STUB_DIR/json.log" | tr -d ' ')
if [ -f "$STUB_DIR/status.\$n.json" ]; then cat "$STUB_DIR/status.\$n.json"; exit 0; fi
cat "$STUB_DIR/status.json"
STATUS

# gh stub: the n-th read of the queue answers queue.<n>.json, else queue.json,
# and fails when neither exists or queue.<n>.fail does; every other GraphQL read
# is the outcome read and says merged.
cat > "$STUB_DIR/bin/gh" <<STUB
#!/usr/bin/env bash
case "\$*" in
  *mergeQueue\(*)
    echo queue >> "$STUB_DIR/calls.log"
    printf '%s\n' "\$*" >> "$STUB_DIR/queue-args"
    n=\$(grep -c '^queue\$' "$STUB_DIR/calls.log")
    [ ! -f "$STUB_DIR/queue.\$n.fail" ] || exit 1
    if [ -f "$STUB_DIR/queue.\$n.json" ]; then cat "$STUB_DIR/queue.\$n.json"; exit 0; fi
    cat "$STUB_DIR/queue.json" 2>/dev/null; exit ;;
  *) printf '%s\n' "\$1 \$2" >> "$STUB_DIR/calls.log" ;;
esac
case "\$1 \$2" in
  "pr merge") echo "Merging pull request #745" ;;
  "api user") echo me ;;
  "api graphql") echo '{"data":{"repository":{"pullRequest":{"state":"MERGED","headRefOid":"$H745","isInMergeQueue":false,"autoMergeRequest":null}}}}' ;;
esac
STUB
cat > "$STUB_DIR/bin/sleep" <<SLEEP
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$STUB_DIR/sleep.log"
SLEEP
chmod +x "$STUB_DIR/pr-status.sh" "$STUB_DIR"/bin/*

st() { # st <file> <queue_active> [action]
    local file="$1" queue="$2" action="${3:-merge}"
    cat > "$STUB_DIR/$file" <<JSON
{ "repo": "o/r", "number": 745, "state": "OPEN", "queue_active": $queue, "queue_entry": null,
  "merge_methods": ["merge"], "cross_repository": false, "author": "me",
  "headOid": "${HEAD_OID:-$H745}", "repo_description": "${ABOUT:-}", "head": "feature/x", "base": "main",
  "viewer_is_author": true,
  "next": {"action": "$action", "why": "stub", "method": "--merge", "reason": "review-required"} }
JSON
}
# queue <file> <held> [<number> <head>]...: <held> says what became of pull
# requests, as "<number>=<state>,<isInMergeQueue>[,<reason of the removal>] ...".
queue() {
    local file="$1" held="" nodes="" n=0 h state inq reason
    for h in $2; do
        IFS=, read -r state inq reason <<<"${h#*=}"
        held="$held,\"h${h%%=*}\":{\"state\":\"$state\",\"isInMergeQueue\":$inq,\"timelineItems\":{\"nodes\":[${reason:+{\"reason\":\"$reason\"\}}]}}"
    done
    shift 2
    while [[ $# -gt 0 ]]; do
        n=$((n + 1))
        nodes="$nodes${nodes:+,}{\"pullRequest\":{\"number\":$1,\"headRefOid\":\"$2\"}}"; shift 2
    done
    printf '{"data":{"repository":{"mergeQueue":{"entries":{"totalCount":%s,"nodes":[%s]}}%s}}}\n' \
        "${TOTAL:-$n}" "$nodes" "$held" > "$STUB_DIR/$file"
}
reset() {
    rm -f "$STUB_DIR"/status*.json "$STUB_DIR"/queue* "$STUB_DIR"/*.log "$STUB_DIR/hang" "$STUB_DIR/fail-fetch"
    : > "$STUB_DIR/calls.log"; : > "$STUB_DIR/git.log"; : > "$STUB_DIR/sleep.log"
    st status.json true
    REMOTE="$ORIGIN"
}
# run <directory> [args]: the URL of the repository leads to $REMOTE.
run() {
    local dir="$1"; shift
    (cd "$dir" && TMPDIR="$STUB_DIR/tmp" PATH="${BIN_ONLY:-$STUB_DIR/bin:$PATH}" \
        GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$REMOTE.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/o/r.git \
        ${RUNNER:-} bash "$SCRIPT" -R o/r 745 "$@" 2>"$STUB_DIR/err")
}
merges() { grep -c '^pr merge$' "$STUB_DIR/calls.log"; }
fetches() { grep -c ' fetch ' "$STUB_DIR/git.log"; }
queue_reads() { grep -c '^queue$' "$STUB_DIR/calls.log"; }
sleeps() { tr '\n' ' ' < "$STUB_DIR/sleep.log" | sed 's/ $//'; }
err() { cat "$STUB_DIR/err"; }
notes() { grep -c 'not checked' "$STUB_DIR/err"; }

echo "case 1: conflict with an entry, both heads in the local clone — exit 1, nothing enqueued"
reset; queue queue.json "" 15 "$H15" 12 "$H12"
out=$(run "$WORK"); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"
says "names the pull request and the file" "#12 (shared file.txt)" "$(err)"
says "is the refusal of the gate" "not merging o/r#745 — wait: conflicts with" "$(err)"
says_not "does not name the clean one" "#15" "$(err)"
check "fetched nothing" 0 "$(fetches)"
says "asks for the queue of the base branch" "base=main" "$(cat "$STUB_DIR/queue-args")"

echo "case 2: no conflict, local clone — merges without a note"
reset; queue queue.json "" 15 "$H15"
out=$(run "$WORK"); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"
check "stderr is empty" "" "$(err)"
check "fetched nothing" 0 "$(fetches)"

echo "case 3: an empty queue — merges, runs no git"
reset; queue queue.json ""
out=$(run "$WORK"); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"
check "stderr is empty" "" "$(err)"
check "no git call" "" "$(cat "$STUB_DIR/git.log")"

echo "case 4: a repository without a merge queue — the queue is not read"
reset; st status.json false; queue queue.json "" 12 "$H12"
out=$(run "$WORK"); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"
check "no read of the queue" 0 "$(queue_reads)"

echo "case 5: conflict, no local clone — fetched into a temporary repository, which is removed"
reset; queue queue.json "" 15 "$H15" 12 "$H12"
out=$(run "$OUTSIDE"); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"
says "names the pull request and the file" "#12 (shared file.txt)" "$(err)"
check "one fetch for all heads" 1 "$(fetches)"
check "no temporary file is left" "" "$(ls -A "$STUB_DIR/tmp")"

echo "case 6: no conflict, no local clone — merges without a note"
reset; queue queue.json "" 15 "$H15"
out=$(run "$OUTSIDE"); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"
check "stderr is empty" "" "$(err)"
check "one fetch" 1 "$(fetches)"

echo "case 7: a shallow clone is not used, because it can lead to a wrong merge base"
git -C "$SHALLOW" merge-tree --write-tree "$HOLD" "$H40" >/dev/null 2>&1; rc=$?
check "the shallow clone reports a conflict" 1 "$rc"
git -C "$WORK" merge-tree --write-tree "$HOLD" "$H40" >/dev/null 2>&1; rc=$?
check "the full clone reports none" 0 "$rc"
reset; HEAD_OID=$HOLD st status.json true; queue queue.json "" 40 "$H40"
out=$(run "$SHALLOW"); rc=$?
check "exit code" 0 "$rc"
check "stderr is empty" "" "$(err)"
check "one fetch" 1 "$(fetches)"

echo "case 8: the heads cannot be fetched — one line, merged"
reset; queue queue.json "" 15 "$H15" 12 "$H12"; REMOTE="$STUB_DIR/missing.git"
out=$(run "$OUTSIDE"); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"
check "one line on stderr" 1 "$(wc -l < "$STUB_DIR/err" | tr -d ' ')"
says "names what was not checked" "not checked for a conflict with #15 #12 in the merge queue" "$(err)"

echo "case 9: the queue cannot be read — one line, merged"
reset
out=$(run "$WORK"); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"
check "one line on stderr" 1 "$(wc -l < "$STUB_DIR/err" | tr -d ' ')"
says "says so" "not checked for a conflict with the merge queue" "$(err)"

echo "case 10: one head is unknown, another conflicts — the conflict decides"
reset; queue queue.json "" 99 "$NOWHERE" 12 "$H12"
out=$(run "$WORK"); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"
says "names the conflict" "#12 (shared file.txt)" "$(err)"
says "names the unknown one" "not checked for a conflict with #99 in the merge queue" "$(err)"

echo "case 11: a fetch that hangs — ended, one line, merged"
reset; queue queue.json "" 12 "$H12"; touch "$STUB_DIR/hang"
start=$SECONDS
out=$(PR_MERGE_QUEUE_CHECK_MAX=1 run "$OUTSIDE"); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"
check "one note" 1 "$(notes)"
check "ended early" yes "$([[ $((SECONDS - start)) -lt 15 ]] && echo yes)"

echo "case 12: no timeout(1) — nothing is fetched, a local clone still answers"
mkdir "$STUB_DIR/few"
for c in bash env jq awk sed tr date ps id mktemp rm cat cut head tail sort basename dirname grep wc ls uname; do
    ln -s "$(command -v "$c")" "$STUB_DIR/few/$c"
done
reset; queue queue.json "" 12 "$H12"
out=$(BIN_ONLY="$STUB_DIR/bin:$STUB_DIR/few" run "$OUTSIDE"); rc=$?
check "exit code" 0 "$rc"
check "one note" 1 "$(notes)"
check "fetched nothing" 0 "$(fetches)"
reset; queue queue.json "" 12 "$H12"
out=$(BIN_ONLY="$STUB_DIR/bin:$STUB_DIR/few" run "$WORK"); rc=$?
check "exit code in the clone" 1 "$rc"

echo "case 13: --dry-run with a conflict — exit 1, no merge command printed"
reset; queue queue.json "" 12 "$H12"
out=$(run "$WORK" --dry-run --wait); rc=$?
check "exit code" 1 "$rc"
check "prints no command" "" "$out"
check "does not wait" "" "$(sleeps)"

echo "case 14: many files — ten are named, the rest is counted"
reset; queue queue.json "" 30 "$H30"
out=$(run "$WORK"); rc=$?
check "exit code" 1 "$rc"
says "counts the rest" "many10.txt and 2 more)" "$(err)"

echo "case 15: more entries than one read returns — says so, merges"
reset; TOTAL=101 queue queue.json "" 15 "$H15"
out=$(run "$WORK"); rc=$?
check "exit code" 0 "$rc"
says "says so" "not checked for a conflict with 100 more entries in the merge queue" "$(err)"

echo "case 16: --wait, the other entry leaves the queue unmerged — merges then"
reset; queue queue.1.json "" 12 "$H12"; queue queue.2.json "12=OPEN,true" 12 "$H12"; queue queue.json "12=OPEN,false,merge_conflict"
out=$(run "$WORK" --wait); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"
check "waited twice" "20 20" "$(sleeps)"
check "says once what it waits for" 1 "$(grep -c 'waiting on o/r#745 — wait: conflicts with' "$STUB_DIR/err")"
says "asks for the other pull request" "h12: pullRequest(number:12)" "$(cat "$STUB_DIR/queue-args")"
check "merged the pair once" 1 "$(grep -c 'merge-tree' "$STUB_DIR/git.log")"

echo "case 16b: --wait, no local clone — a pair that was tested is not fetched again"
reset; queue queue.1.json "" 12 "$H12" 15 "$H15"; queue queue.json "12=OPEN,false,manual" 15 "$H15"
out=$(run "$OUTSIDE" --wait); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"
check "one fetch" 1 "$(fetches)"

echo "case 16c: the list still shows an entry of this pull request with an old head — ignored"
reset; queue queue.json "" 745 "$H12"
out=$(run "$WORK"); rc=$?
check "exit code" 0 "$rc"
check "stderr is empty" "" "$(err)"

echo "case 17: --wait, the other entry merges — exit 1, rebase, not enqueued"
reset; queue queue.1.json "" 12 "$H12"; queue queue.json "12=MERGED,false,merged"
out=$(run "$WORK" --wait); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"
says "names the step" "not merging o/r#745 — rebase: conflicts with #12, which has merged" "$(err)"
says "names the file" "shared file.txt" "$(err)"

echo "case 18: --wait, the list reads empty while the other entry is still queued — waits on"
reset; queue queue.1.json "" 12 "$H12"; queue queue.2.json "12=OPEN,true"; queue queue.json "12=MERGED,false,merged"
out=$(run "$WORK" --wait); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"
check "waited twice" "20 20" "$(sleeps)"

echo "case 19: --wait, a read of the queue fails after a conflict — waits on"
reset; queue queue.1.json "" 12 "$H12"; touch "$STUB_DIR/queue.2.fail"; queue queue.json "12=MERGED,false,merged"
out=$(run "$WORK" --wait); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"
check "waited twice" "20 20" "$(sleeps)"

echo "case 20: --wait, the conflict stays until --max-wait — exit 75, the time is over"
reset; queue queue.1.json "" 12 "$H12"; queue queue.json "12=OPEN,true" 12 "$H12"
out=$(run "$WORK" --wait --interval 20 --max-wait 40); rc=$?
check "exit code" 75 "$rc"
check "nothing merged" 0 "$(merges)"
says "names the conflict" "still wait: conflicts with" "$(err)"

echo "case 21: a refusal right after the first read — no temporary file is left"
reset; ABOUT="Mirror of example.org/r" st status.json true; queue queue.json "" 15 "$H15"
out=$(run "$OUTSIDE"); rc=$?
check "exit code" 1 "$rc"
says "is the refusal of a mirror" "the repository is a mirror" "$(err)"
check "no temporary file is left" "" "$(ls -A "$STUB_DIR/tmp")"

echo "case 22: --wait, two conflicts, and the second one merges — exit 1, rebase"
reset; queue queue.1.json "" 12 "$H12" 30 "$H30"; queue queue.json "12=OPEN,false,manual 30=MERGED,false,merged"
out=$(run "$WORK" --wait); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"
says "names the one that merged" "rebase: conflicts with #30, which has merged" "$(err)"
says "asks for both" "h30: pullRequest(number:30)" "$(cat "$STUB_DIR/queue-args")"

echo "case 23: --wait, the queue merged the other entry, which still reads as open — exit 1, rebase"
reset; queue queue.1.json "" 12 "$H12"; queue queue.json "12=OPEN,false,merged"
out=$(run "$WORK" --wait); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"

echo "case 24: no local clone, one head cannot be fetched — the conflict with the other one is found"
reset; queue queue.json "" 99 "$NOWHERE" 12 "$H12"
out=$(run "$OUTSIDE"); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"
says "names the conflict" "#12 (shared file.txt)" "$(err)"
says "names the unknown one" "not checked for a conflict with #99 in the merge queue" "$(err)"

echo "case 25: --wait, a head that could not be fetched is tried again at the next read"
reset; queue queue.1.json "" 12 "$H12" 30 "$H30"; queue queue.2.json "12=OPEN,false,manual" 30 "$H30"
queue queue.json "30=MERGED,false,merged"
printf '1\n3\n' > "$STUB_DIR/fail-fetch" # the one for both heads, and the one for #30
out=$(run "$OUTSIDE" --wait); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"
says "names #30 as not checked at first" "not checked for a conflict with #30 in the merge queue" "$(err)"
says "finds its conflict later" "rebase: conflicts with #30, which has merged" "$(err)"

echo "case 26: --self-reviewed with a conflict — no attestation is posted without --wait"
reset; st status.json true request-review; queue queue.json "" 12 "$H12"
out=$(run "$WORK" --self-reviewed); rc=$?
check "exit code" 1 "$rc"
check "no comment" 0 "$(grep -c '^pr comment$' "$STUB_DIR/calls.log")"
says "names the conflict" "#12 (shared file.txt)" "$(err)"
out=$(run "$WORK" --self-reviewed --wait --dry-run); rc=$?
check "exit code of the dry run" 1 "$rc"
reset; st status.1.json true request-review; queue queue.json "" 15 "$H15"
out=$(run "$WORK" --self-reviewed); rc=$?
check "exit code without a conflict" 0 "$rc"
check "one comment without a conflict" 1 "$(grep -c '^pr comment$' "$STUB_DIR/calls.log")"

echo "case 27: Ctrl-C while a fetch hangs — nothing is merged"
reset; queue queue.json "" 12 "$H12"; touch "$STUB_DIR/hang"
out=$(RUNNER="timeout -s INT 2" PR_MERGE_QUEUE_CHECK_MAX=4 run "$OUTSIDE")
timeout 5 tail -f /dev/null
check "nothing merged" 0 "$(merges)"
check "no temporary file is left" "" "$(ls -A "$STUB_DIR/tmp")"

echo "case 28: a partial clone without timeout(1) — no content is fetched, one line, merged"
git clone -q --no-checkout --filter=blob:none "file://$ORIGIN" "$STUB_DIR/partial"
reset; queue queue.json "" 12 "$H12"; touch "$STUB_DIR/hang"
start=$SECONDS
out=$(BIN_ONLY="$STUB_DIR/bin:$STUB_DIR/few" run "$STUB_DIR/partial"); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"
check "one note" 1 "$(notes)"
check "ended early" yes "$([[ $((SECONDS - start)) -lt 15 ]] && echo yes)"

echo "case 29: --wait, the other entry gets a head without a conflict — merges"
reset; queue queue.1.json "" 12 "$H12"; queue queue.json "12=OPEN,true" 12 "$H15"
out=$(run "$WORK" --wait); rc=$?
check "exit code" 0 "$rc"
check "merged once" 1 "$(merges)"

echo "case 30: --wait, a second conflict enters the queue and merges, the first is dropped — exit 1, rebase"
reset; queue queue.1.json "" 12 "$H12"; queue queue.2.json "12=OPEN,true" 12 "$H12" 30 "$H30"
queue queue.json "12=OPEN,false,manual 30=MERGED,false,merged"
out=$(run "$WORK" --wait); rc=$?
check "exit code" 1 "$rc"
check "nothing merged" 0 "$(merges)"
says "asks for the second one" "h30: pullRequest(number:30)" "$(cat "$STUB_DIR/queue-args")"

echo
if [[ "$fail" == "0" ]]; then echo "PASS"; else echo "FAIL"; fi
exit "$fail"
