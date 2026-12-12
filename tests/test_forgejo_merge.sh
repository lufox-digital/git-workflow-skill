#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: forgejo-merge.sh merges only when every gate passes, and a
# refusing gate leaves the server untouched.
#
# The script first lived as a code block in pull-request-workflow.md. Four
# review rounds on lufox-digital/git-workflow-skill#462 each found new defects
# in it, the first of them a red CI run that passed the gate. These cases pin
# each gate: a refusal exits 1, the base branch on the "server" does not move,
# and the throwaway worktree is gone afterwards.
#
# The Forgejo API is a curl stub that answers from JSON files per case; the
# "server" is a local bare repository with refs/pull/1/head, as Forgejo keeps
# it. Signing uses a throwaway SSH key in a private git config, so the test
# needs no key, agent or network of the machine it runs on.

set -uo pipefail

REAL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/forgejo-merge.sh"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT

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
        *)      echo "  FAIL $1: output does not contain '$2'"; while IFS= read -r l; do echo "         | $l"; done <<<"$3"; fail=1 ;;
    esac
}

# --- isolation: no config, key or agent of the host -----------------------
export HOME="$ROOT/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$ROOT/gitconfig"
unset SSH_AUTH_SOCK GIT_DIR GIT_WORK_TREE
mkdir -p "$HOME"
ssh-keygen -q -t ed25519 -N '' -C test -f "$ROOT/key" >/dev/null
ssh-keygen -q -t ed25519 -N '' -C stranger -f "$ROOT/stranger" >/dev/null
printf 'test@example.org namespaces="git" %s\n' "$(cat "$ROOT/key.pub")" > "$ROOT/allowed_signers"
git config --global user.name "Test Merger"
git config --global user.email test@example.org
git config --global init.defaultBranch main
git config --global gpg.format ssh
git config --global user.signingkey "$ROOT/key"
git config --global gpg.ssh.allowedSignersFile "$ROOT/allowed_signers"
git config --global commit.gpgsign false
git config --global advice.detachedHead false

# --- curl stub: URL path after /repos/o/r/ -> file name -------------------
# pulls/1 -> pulls_1.json; a file <key>.<n>.json answers the n-th call
# instead, so a case can change the PR between the gate and the push.
mkdir -p "$ROOT/bin"
cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/args.log"
cat >> "$FAKE_DIR/stdin.log"
url="${@: -1}"
p="${url#*/api/v1/repos/o/r/}"
k=$(printf '%s' "$p" | tr '/?=&' '____')
c="$FAKE_DIR/.count_$k"
n=$(( $(cat "$c" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$c"
f="$FAKE_DIR/$k.json"
[ -f "$FAKE_DIR/$k.$n.json" ] && f="$FAKE_DIR/$k.$n.json"
[ -f "$f" ] || { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
cat "$f"
STUB
chmod +x "$ROOT/bin/curl"

# --- one case: server repo, PR head, clone, default API answers -----------
#   setup <name> [unsigned] [conflict] [already-merged]
setup() {
    D="$ROOT/$1"; shift
    mkdir -p "$D/api" "$D/tmp"
    git init -q --bare "$D/origin.git"
    git clone -q "$D/origin.git" "$D/seed" 2>/dev/null
    (
        cd "$D/seed" || exit 1
        echo base > f; git add f; git commit -q -m base
        git push -q origin HEAD:main
        git switch -q -c feat
        echo pr > f; git add f
        case " $* " in
            *" unsigned "*)    git commit -q -m pr ;;
            *" unknown-key "*) git -c user.signingkey="$ROOT/stranger" commit -q -S -m pr ;;
            *)                 git commit -q -S -m pr ;;
        esac
        git push -q origin HEAD:refs/pull/1/head
        case " $* " in
            *" conflict "*)
                git switch -q main; echo other > f; git commit -q -am other
                git push -q origin HEAD:main ;;
            *" already-merged "*)
                git push -q origin HEAD:main ;;
        esac
    )
    SHA=$(git -C "$D/origin.git" rev-parse refs/pull/1/head)
    git clone -q "$D/origin.git" "$D/work" 2>/dev/null
    pr_json open "$SHA" main > "$D/api/pulls_1.json"
    rule '{}'
    status success '[{"status":"success","context":"ci/test"}]'
    reviews "$(approval 1 "$SHA")"
}
pr_json() { # pr_json <state> <sha> <base> [draft]
    printf '{"state":"%s","merged":false,"draft":%s,"head":{"sha":"%s"},"base":{"ref":"%s"}}' "$1" "${4:-false}" "$2" "$3"
}
rule() { # rule <json>: merged over a rule that allows everything
    jq -n --argjson r "$1" '{name: "main", user_can_push: true, user_can_merge: true,
        enable_status_check: false, status_check_contexts: [], required_approvals: 0} + $r' \
        > "$D/api/branches_main.json"
}
status() { # status <state> <statuses> [n]: with n, only the n-th read gets it
    printf '{"state":"%s","statuses":%s}' "$1" "$2" > "$D/api/commits_${SHA}_status_limit_50${3:+.$3}.json"
}
reviews() { printf '[%s]' "$1" > "$D/api/pulls_1_reviews_limit_50${2:+.$2}.json"; }
approval() { # approval <user> <commit> [state] [official] [stale] [dismissed]
    printf '{"id":%s,"user":{"id":%s},"state":"%s","official":%s,"stale":%s,"dismissed":%s,"commit_id":"%s"}' \
        "$1" "$1" "${3:-APPROVED}" "${4:-true}" "${5:-false}" "${6:-false}" "$2"
}

# run [args...]: runs the script in the clone; sets RC, OUT, MOVED, LEFT.
run() {
    local before after
    before=$(git -C "$D/origin.git" rev-parse main)
    OUT=$(cd "$D/work" && env FAKE_DIR="$D/api" TMPDIR="$D/tmp" PATH="$ROOT/bin:$PATH" \
        FORGEJO_URL=http://forgejo.test FORGEJO_TOKEN=secret-token \
        timeout 60 bash "$REAL" "$@" 2>&1)
    RC=$?
    after=$(git -C "$D/origin.git" rev-parse main)
    MOVED=no; [ "$before" = "$after" ] || MOVED=yes
    LEFT=$(find "$D/tmp" -mindepth 1 -maxdepth 1 | wc -l)
    LEFT="$LEFT/$(git -C "$D/work" worktree list | wc -l)"
}
merge() { run -R o/r 1; }

refused() { # refused <case> <message>
    check "$1: exit 1" 1 "$RC"
    check "$1: main did not move" no "$MOVED"
    check "$1: no worktree left" 0/1 "$LEFT"
    says  "$1: says why" "$2" "$OUT"
}

echo "red CI on the head SHA"
setup red-ci; status failure '[{"status":"failure","context":"ci/test"}]'; merge
refused red-ci "CI on $SHA is not green"

echo "no CI reported at all"
setup no-ci; status '' '[]'; merge
refused no-ci "is not green (state: )"

echo "happy path"
setup happy; merge
check "happy: exit 0" 0 "$RC"
check "happy: main moved" yes "$MOVED"
check "happy: no worktree left" 0/1 "$LEFT"
check "happy: merge commit has two parents" 2 "$(git -C "$D/origin.git" log -1 --format=%P main | wc -w)"
check "happy: merge commit is signed" G "$(git -C "$D/origin.git" log -1 --format=%G? main)"
says  "happy: merge commit is signed off" "Signed-off-by: Test Merger" "$(git -C "$D/origin.git" log -1 --format=%B main)"
check "happy: second parent is the PR head" "$SHA" "$(git -C "$D/origin.git" rev-parse main^2)"
says  "happy: token sent as header" "Authorization: token secret-token" "$(cat "$D/api/stdin.log")"
case "$(cat "$D/api/args.log")" in
    *secret-token*) check "happy: token not in curl's argv" absent present ;;
    *)              check "happy: token not in curl's argv" absent absent ;;
esac
run --check-merged -R o/r 1
check "happy: --check-merged exit 0" 0 "$RC"
says  "happy: --check-merged says so" "head $SHA is in main" "$OUT"

echo "--check-merged before any merge, and in a shallow clone"
# file:// clone: a local-path clone would copy refs/pull/* objects along.
setup unmerged; rm -rf "$D/work"; git clone -q "file://$D/origin.git" "$D/work" 2>/dev/null
check "unmerged: PR head not in the clone yet" missing "$(git -C "$D/work" cat-file -e "$SHA^{commit}" 2>/dev/null && echo present || echo missing)"
run --check-merged -R o/r 1
check "unmerged: exit 1" 1 "$RC"
says  "unmerged: says so" "is NOT in main" "$OUT"
rm -rf "$D/work"; git clone -q --depth 1 "file://$D/origin.git" "$D/work" 2>/dev/null
run --check-merged -R o/r 1
check "shallow: exit 3" 3 "$RC"
says  "shallow: says unknown" "unknown:" "$OUT"

echo "draft PR"
setup draft; pr_json open "$SHA" main true > "$D/api/pulls_1.json"; merge
refused draft "PR 1 is a draft"

echo "PR turned into a draft during the merge"
setup draft-late; pr_json open "$SHA" main true > "$D/api/pulls_1.2.json"; merge
refused draft-late "PR changed during the merge"

echo "shallow clone"
setup shallow-merge; rm -rf "$D/work"; git clone -q --depth 1 "file://$D/origin.git" "$D/work" 2>/dev/null
merge
refused shallow-merge "this clone is shallow"

echo "status context with a line break"
setup ctx-newline
rule '{"enable_status_check":true,"status_check_contexts":["ci/required"]}'
status success '[{"status":"success","context":"other\nsuccess\tci/required"}]'
merge
refused ctx-newline "contains a tab or line break"

echo "CI turns red while the merge runs"
setup ci-late; status failure '[{"status":"failure","context":"ci/test"}]' 2; merge
refused ci-late "CI on $SHA is not green"

echo "approval withdrawn while the merge runs"
setup review-late; reviews '' 2; merge
refused review-late "needs 1 official approval(s)"

echo "log.showSignature set in the user's config"
setup show-signature; git -C "$D/work" config log.showSignature true; merge
check "show-signature: exit 0" 0 "$RC"
check "show-signature: main moved" yes "$MOVED"

echo "PR not open"
setup closed; pr_json closed "$SHA" main > "$D/api/pulls_1.json"; merge
refused closed "PR 1 is not open"

echo "no push right on the base branch"
setup no-push; rule '{"user_can_push":false}'; merge
refused no-push "you may not push to main"

echo "no merge right on the base branch (merge allowlist)"
setup no-merge; rule '{"user_can_merge":false}'; merge
refused no-merge "you may not merge into main"

echo "branch endpoint answered for another branch"
setup other-rule; rule '{"name":"mai"}'; merge
refused other-rule "answered for 'mai', not 'main'"

echo "branch rule unreadable (404)"
setup branch-404; rm "$D/api/branches_main.json"; merge
check "branch-404: exit is curl's" 22 "$RC"
check "branch-404: main did not move" no "$MOVED"

echo "required context did not report"
setup ctx-missing
rule '{"enable_status_check":true,"status_check_contexts":["ci/lint"]}'
merge
refused ctx-missing "required check 'ci/lint' did not report"

echo "required context reported but not success"
setup ctx-pending
rule '{"enable_status_check":true,"status_check_contexts":["ci/*"]}'
status success '[{"status":"success","context":"ci/test"},{"status":"pending","context":"ci/lint"}]'
merge
refused ctx-pending "required check 'ci/lint' is pending"

echo "required glob pattern matched and green"
setup ctx-glob
rule '{"enable_status_check":true,"status_check_contexts":["ci/*"]}'
merge
check "ctx-glob: exit 0" 0 "$RC"
check "ctx-glob: main moved" yes "$MOVED"

echo "brace pattern"
setup brace
rule '{"enable_status_check":true,"status_check_contexts":["ci/{test,lint}"]}'
merge
refused brace "uses {a,b} or an extglob"

echo "extglob pattern"
setup extglob
rule '{"enable_status_check":true,"status_check_contexts":["ci/@(test|lint)"]}'
merge
refused extglob "uses {a,b} or an extglob"

echo "two approvals required, one given"
setup need-2-have-1; rule '{"required_approvals":2}'; merge
refused need-2-have-1 "needs 2 official approval(s)"

echo "two approvals required, two given"
setup need-2-have-2; rule '{"required_approvals":2}'
reviews "$(approval 1 "$SHA"),$(approval 2 "$SHA")"; merge
check "need-2-have-2: exit 0" 0 "$RC"
check "need-2-have-2: main moved" yes "$MOVED"

echo "unprotected branch still needs one approval"
setup no-review; reviews ''; merge
refused no-review "needs 1 official approval(s)"

echo "approval not official"
setup unofficial; reviews "$(approval 1 "$SHA" APPROVED false)"; merge
refused unofficial "needs 1 official approval(s)"

echo "approval on an older commit"
setup old-commit; reviews "$(approval 1 0000000000000000000000000000000000000000)"; merge
refused old-commit "needs 1 official approval(s)"

echo "approval stale"
setup stale; reviews "$(approval 1 "$SHA" APPROVED true true)"; merge
refused stale "needs 1 official approval(s)"

echo "approval dismissed"
setup dismissed; reviews "$(approval 1 "$SHA" APPROVED true false true)"; merge
refused dismissed "needs 1 official approval(s)"

echo "official change request beside an approval"
setup change-request; reviews "$(approval 1 "$SHA"),$(approval 2 "$SHA" REQUEST_CHANGES)"; merge
refused change-request "no change request"

echo "pending official review request beside an approval"
setup review-request; reviews "$(approval 1 "$SHA"),$(approval 2 "$SHA" REQUEST_REVIEW)"; merge
refused review-request "no pending review request"

echo "full page of statuses"
setup full-status
status success "[$(for i in $(seq 1 50); do printf '{"status":"success","context":"c%s"},' "$i"; done | sed 's/,$//')]"
merge
refused full-status "50 or more statuses"

echo "full page of reviews"
setup full-review
reviews "$(for i in $(seq 1 50); do approval "$i" "$SHA"; printf ','; done | sed 's/,$//')"
merge
refused full-review "50 or more reviews"

echo "PR head moved after the gates"
setup head-moved
(cd "$D/seed" || exit 1; echo more > g && git add g && git commit -q -S -m more && git push -q -f origin HEAD:refs/pull/1/head)
merge
refused head-moved "PR head moved"

echo "unsigned PR commit"
setup unsigned unsigned; merge
refused unsigned "unsigned or their signature is not verified"

echo "PR commit signed by a key outside the allowed-signers file"
setup unknown-key unknown-key; merge
check "unknown-key: git reads the signature as U" U "$(git -C "$D/origin.git" log -1 --format=%G? "$SHA")"
refused unknown-key "unsigned or their signature is not verified"

echo "PR head already in the base branch"
setup already already-merged; merge
refused already "nothing to merge"

echo "merge conflict"
setup conflict conflict; merge
refused conflict "merge conflict: ask the PR author"

echo "signing fails"
setup sign-fails
(cd "$D/work" || exit 1; git config user.signingkey "$ROOT/missing-key")
merge
refused sign-fails "merge failed before a conflict"

echo "post-checkout hook fails in the throwaway worktree"
setup hook-fails
mkdir -p "$D/hooks"; printf '#!/bin/sh\nexit 3\n' > "$D/hooks/post-checkout"; chmod +x "$D/hooks/post-checkout"
git -C "$D/work" config core.hooksPath "$D/hooks"
merge
check "hook-fails: git's exit code passed on" 3 "$RC"
check "hook-fails: main did not move" no "$MOVED"
check "hook-fails: no worktree left" 0/1 "$LEFT"

echo "PR retargeted during the merge"
setup retargeted; pr_json open "$SHA" develop > "$D/api/pulls_1.2.json"; merge
refused retargeted "PR changed during the merge"

echo "PR closed during the merge"
setup closed-late; pr_json closed "$SHA" main > "$D/api/pulls_1.2.json"; merge
refused closed-late "PR changed during the merge"

echo "usage errors"
setup usage
run 1;               check "usage: no -R exits 2" 2 "$RC"
run -R o/r x1;       check "usage: bad number exits 2" 2 "$RC"
run -R o 1;          check "usage: bad repo exits 2" 2 "$RC"
run -R o/r 1 --nope; check "usage: unknown flag exits 2" 2 "$RC"
check "usage: main did not move" no "$MOVED"

if [ "$fail" -ne 0 ]; then
    echo "FAILED"
    exit 1
fi
echo "all passed"
