#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# pr-status.sh and pr-merge.sh without a pull request number take the one of the
# current branch. gh refuses "pr view --repo <repo>" without a number, so that
# call can never resolve it; the scripts ask "gh pr view" without --repo.
#
# Each way this can fail has its own message with gh's error in it. pr-merge.sh
# says which pull request it resolved, and merges only when the local HEAD is
# its head commit.
#
# Real git repositories; gh is a stub whose error texts are those of gh 2.108.0.

set -uo pipefail
unset GH_HOST GH_REPO

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/skills/git-workflow/scripts"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 XDG_CACHE_HOME="$WORK/cache"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org
export GIT_CEILING_DIRECTORIES="$WORK"

MERGE_CALL="pr merge"
fail=0
check() {
  local label="$1" want="$2" got="$3"
  if [[ "$want" == "$got" ]]; then echo "  ok   $label"
  else echo "  FAIL $label: expected '$want', got '$got'"; fail=1; fi
}
holds() {
  local label="$1" needle="$2" text="$3"
  if [[ "$text" == *"$needle"* ]]; then echo "  ok   $label"
  else echo "  FAIL $label: '$needle' not in: $text"; fail=1; fi
}
lacks() {
  local label="$1" needle="$2" text="$3"
  if [[ "$text" != *"$needle"* ]]; then echo "  ok   $label"
  else echo "  FAIL $label: '$needle' in: $text"; fail=1; fi
}

mkdir -p "$WORK/bin" "$WORK/none"
git init -q -b f "$WORK/clone"
git -C "$WORK/clone" commit -q --allow-empty -m one
HEAD_OID="$(git -C "$WORK/clone" rev-parse HEAD)"

# gh: "pr view" answers view.json, or fails with the text in view.err; "pr
# view" with --repo and no number fails as the real gh does; "pr list" answers
# list.json or fails with list.err; "pr merge" marks the pull request merged.
cat > "$WORK/bin/gh" <<STUB
#!/usr/bin/env bash
printf '%s host=%s\n' "\$*" "\${GH_HOST-unset}" >> "$WORK/calls"
case "\$1 \$2" in
  "pr view")
    case " \$* " in *" --repo "*) echo "argument required when using the --repo flag" >&2; exit 1 ;; esac
    [ ! -f "$WORK/view.err" ] || { cat "$WORK/view.err" >&2; exit 1; }
    echo "hint: if you need to wait for this pull request" >&2
    cat "$WORK/view.json"; exit 0 ;;
  "pr list")
    case " \$* " in *" --head "*) ;; *) exit 0 ;; esac
    [ ! -f "$WORK/list.err" ] || { cat "$WORK/list.err" >&2; exit 1; }
    cat "$WORK/list.json"; exit 0 ;;
  "api user") echo someone; exit 0 ;;
  "repo view") echo "gh: repo view failed" >&2; exit 1 ;;
  "pr merge") sed -i 's/"state": "OPEN"/"state": "MERGED"/' "$WORK/graphql.json"; exit 0 ;;
esac
for a in "\$@"; do
  case "\$a" in repos/*/rules/branches/*) echo '[]'; exit 0 ;; esac
done
# A second graphql answer stands for a push while --wait waits.
if [ -f "$WORK/graphql.next" ] && [ -f "$WORK/read1" ]; then cat "$WORK/graphql.next"; exit 0; fi
case "\$1 \$2" in "api graphql") : > "$WORK/read1" ;; esac
cat "$WORK/graphql.json"
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/gh" "$WORK/bin/sleep"

# gate <file> <head oid> <CheckRun status> [unreviewed]: a clean, approved pull
# request o/r#7, or one whose gate answers request-review
gate() {
  local file="$1" oid="$2" status="$3" unreviewed="${4:-}"
  python3 - "$WORK/$file" "$oid" "$status" "$unreviewed" <<'PY'
import json, sys
path, head, status, unreviewed = sys.argv[1:5]
done = status == "COMPLETED"
json.dump({"data": {"viewer": {"login": "someone"}, "repository": {
    "nameWithOwner": "o/r",
    "mergeCommitAllowed": True, "rebaseMergeAllowed": False, "squashMergeAllowed": False,
    "pullRequest": {
        "number": 7, "title": "Add the thing", "state": "OPEN", "isDraft": False,
        "isInMergeQueue": False, "autoMergeRequest": None,
        "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN",
        "reviewDecision": None if unreviewed else "APPROVED",
        "author": {"login": "someone", "__typename": "User"},
        "baseRefName": "main", "headRefName": "f", "headRefOid": head, "isCrossRepository": False,
        "comments": {"nodes": []}, "reviewRequests": {"nodes": []}, "reviewThreads": {"nodes": []},
        "reviews": {"nodes": [] if unreviewed else [{"author": {"login": "rev"}, "state": "APPROVED",
                               "commit": {"oid": head}, "body": ""}]},
        "commits": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": {
            "state": "SUCCESS", "contexts": {"pageInfo": {"hasNextPage": False}, "nodes": [
                {"__typename": "CheckRun", "name": "CI", "status": status, "detailsUrl": "u",
                 "conclusion": "SUCCESS" if done else None,
                 "startedAt": "2026-12-10T00:30:00Z"}]}}}}]},
        "allCommits": {"nodes": [{"commit": {"oid": head, "signature": {"isValid": True}}}]},
    }}}}, open(path, "w"))
PY
}
OWNER='"headRepositoryOwner": {"login": "o"}'
reset() {
  rm -f "$WORK"/*.err "$WORK/graphql.next" "$WORK/read1"
  echo '{"number": 7, "state": "OPEN", "url": "https://github.com/o/r/pull/7", "headRefName": "f", '"$OWNER"'}' > "$WORK/view.json"
  echo '[{"number": 7, "baseRefName": "main", '"$OWNER"'}]' > "$WORK/list.json"
  gate graphql.json "$HEAD_OID" COMPLETED
}
# run <dir> <script> <args...>: sets rc, out, err, calls
run() {
  local dir="$1" script="$2"; shift 2
  : > "$WORK/calls"
  out=$(cd "$dir" && PATH="$WORK/bin:$PATH" "$SCRIPTS/$script" "$@" 2>"$WORK/err"); rc=$?
  err=$(cat "$WORK/err"); calls=$(cat "$WORK/calls")
}
CLONE="$WORK/clone"

echo "case 1: the branch has one open pull request"
reset
run "$CLONE" pr-status.sh --json
check "pr-status: exit" 0 "$rc"
check "pr-status: reads o/r#7" "o/r#7" "$(jq -r '"\(.repo)#\(.number)"' <<<"$out")"
holds "the gate is read on the host of the pull request" "api graphql -f owner=o -f name=r -F pr=7" "$calls"
lacks "no gate read without a host" "host=unset" "$(grep '^api' "$WORK/calls")"
run "$CLONE" pr-merge.sh
check "pr-merge: exit" 0 "$rc"
holds "pr-merge: says which one it resolved" "resolves to o/r#7: Add the thing" "$err"
holds "pr-merge: merges it, bound to the head" "pr merge 7 --repo o/r --merge --match-head-commit $HEAD_OID" "$calls"
lacks "pr-merge: every gh call after the resolution names the host" "host=unset" "$(grep -v '^pr view --json number,state' "$WORK/calls")"

echo "case 2: each failure has its own message and quotes gh, and nothing is read or merged"
# refused <label> <dir> <text> <gh's error>
refused() {
  local label="$1" dir="$2" text="$3" gherr="$4" script
  for script in pr-status.sh pr-merge.sh; do
    run "$dir" "$script"
    check "$label, $script: exit" 2 "$rc"
    holds "$label, $script: message" "$text" "$err"
    holds "$label, $script: gh's error" "$gherr" "$err"
    lacks "$label, $script: no gate read" "api graphql" "$calls"
    lacks "$label, $script: no merge" "$MERGE_CALL" "$calls"
  done
}
reset; echo 'no pull requests found for branch "f"' > "$WORK/view.err"
refused "no pull request" "$CLONE" "no pull request for the branch f; pass a number" 'no pull requests found for branch "f"'
reset; echo 'could not determine current branch: failed to run git: not on any branch' > "$WORK/view.err"
git -C "$CLONE" checkout -q --detach
refused "detached HEAD" "$CLONE" "detached HEAD" "not on any branch"
git -C "$CLONE" checkout -q f
reset; echo 'HTTP 502: Bad Gateway (https://api.github.com/graphql)' > "$WORK/view.err"
refused "failed gh call" "$CLONE" "gh could not read the pull request of the branch f" "HTTP 502: Bad Gateway"
reset; echo 'failed to run git: fatal: not a git repository' > "$WORK/view.err"
refused "no checkout" "$WORK/none" "not in a git checkout; pass -R owner/repo" "not a git repository"
reset; echo '[{"number": 7, "baseRefName": "main", '"$OWNER"'}, {"number": 9, "baseRefName": "dev", '"$OWNER"'}]' > "$WORK/list.json"
refused "two open pull requests" "$CLONE" "more than one open pull request for the branch f: #7 into main, #9 into dev" "gh pr view picked #7"
# forks <n>: list.json with o/r#7 and n pull requests of other owners
forks() {
  local count="$1"
  jq -cn --argjson n "$count" '[{number: 7, baseRefName: "main", headRepositoryOwner: {login: "o"}}]
    + [range($n) | {number: (1000 + .), baseRefName: "main", headRepositoryOwner: {login: "fork\(.)"}}]' > "$WORK/list.json"
}
reset; forks 99
refused "full list" "$CLONE" "100 or more open pull requests have a head branch named f" "pass the number"
reset; forks 98
run "$CLONE" pr-status.sh --json
check "99 rows are the whole list: exit" 0 "$rc"
check "99 rows are the whole list: reads o/r#7" 7 "$(jq -r .number <<<"$out")"
reset; echo 'HTTP 403: rate limit' > "$WORK/list.err"
refused "failed list" "$CLONE" "could not list the open pull requests of the branch f" "HTTP 403: rate limit"
reset; sed -i 's/github.com/ghe.example.com/' "$WORK/view.json"
refused "pull request on another host" "$CLONE" "is on ghe.example.com, but GH_HOST is unset; set GH_HOST=ghe.example.com" "ghe.example.com"
reset
run "$CLONE" pr-merge.sh -R o/r
check "-R without a number: exit" 2 "$rc"
holds "-R without a number: message" "-R o/r needs a pull request number" "$err"
check "-R without a number: no gh call" "" "$calls"
run "$CLONE" pr-status.sh 7
check "a number, repository unreadable: exit" 2 "$rc"
holds "a number, repository unreadable: gh's error" "gh: repo view failed" "$err"

reset; echo 'none of the git remotes configured for this repository point to a known GitHub host.' > "$WORK/view.err"
refused "GitLab checkout" "$CLONE" "no GitHub remote in this checkout; pass -R owner/repo and the number, or -R host/group/project" "known GitHub host"

echo "case 3: the same branch name in another fork is not a second pull request"
reset; echo '[{"number": 7, "baseRefName": "main", '"$OWNER"'}, {"number": 9, "baseRefName": "main", "headRepositoryOwner": {"login": "stranger"}}]' > "$WORK/list.json"
run "$CLONE" pr-status.sh --json
check "exit" 0 "$rc"
check "reads o/r#7" 7 "$(jq -r .number <<<"$out")"

echo "case 4: GH_HOST names the host of the pull request"
reset; sed -i 's/github.com/ghe.example.com/' "$WORK/view.json"
export GH_HOST=GHE.example.com
run "$CLONE" pr-merge.sh
check "exit" 0 "$rc"
holds "merges there" "pr merge 7 --repo o/r --merge --match-head-commit $HEAD_OID --delete-branch host=GHE.example.com" "$calls"
unset GH_HOST

echo "case 5: pr-merge.sh refuses when the local HEAD is not the head of the pull request"
other=0123456789abcdef0123456789abcdef01234567
reset; gate graphql.json "$other" COMPLETED
for args in "" --dry-run --self-reviewed; do
  # shellcheck disable=SC2086  # an empty value stands for no argument
  run "$CLONE" pr-merge.sh $args
  check "pr-merge $args: exit" 2 "$rc"
  holds "pr-merge $args: names both commits" "local HEAD ${HEAD_OID:0:8} at the start of this call is not its head commit 01234567" "$err"
  lacks "pr-merge $args: no merge" "$MERGE_CALL" "$calls"
  lacks "pr-merge $args: no comment" "pr comment" "$calls"
done
run "$CLONE" pr-status.sh --json
check "pr-status.sh still reports the pull request" 7 "$(jq -r .number <<<"$out")"
run "$CLONE" pr-merge.sh -R o/r 7
check "named: merges without the comparison" 0 "$rc"
holds "named: the command is the plain one" "pr merge 7 --repo o/r --merge --delete-branch host=" "$calls"
lacks "named: nothing is said about the current branch" "no pull request named" "$err"

reset; gate graphql.json "$other" COMPLETED unreviewed
run "$CLONE" pr-merge.sh -R o/r 7 --self-reviewed
holds "control: named, --self-reviewed posts the attestation here" "pr comment 7" "$calls"
run "$CLONE" pr-merge.sh --self-reviewed
check "unreviewed, --self-reviewed: exit" 2 "$rc"
lacks "unreviewed, --self-reviewed: refused before anything is posted" "pr comment" "$calls"

echo "case 5a: a local branch that stands for the pull request of another branch"
reset; git -C "$CLONE" checkout -q -b task
run "$CLONE" pr-merge.sh
check "exit" 2 "$rc"
holds "names both branches" "its branch f is not the local branch task" "$err"
lacks "no merge" "$MERGE_CALL" "$calls"
git -C "$CLONE" checkout -q f

echo "case 5b: a merged or closed pull request is reported as such, not as a head mismatch"
for state in MERGED CLOSED; do
  reset; gate graphql.json "$other" COMPLETED
  sed -i "s/\"state\": \"OPEN\"/\"state\": \"$state\"/" "$WORK/graphql.json" "$WORK/view.json"
  echo '[]' > "$WORK/list.json"
  run "$CLONE" pr-status.sh --json
  check "$state, pr-status.sh: exit" 0 "$rc"
  run "$CLONE" pr-merge.sh
  check "$state, pr-merge.sh: exit" 1 "$rc"
  holds "$state, pr-merge.sh: says so" "none: PR is $state" "$err"
  lacks "$state, pr-merge.sh: no advice to push" "Push or pull" "$err"
  lacks "$state, pr-merge.sh: no merge" "$MERGE_CALL" "$calls"
done

echo "case 6: a head that moves while --wait waits is not merged"
reset; gate graphql.json "$HEAD_OID" IN_PROGRESS; sed -i 's/"CLEAN"/"UNSTABLE"/' "$WORK/graphql.json"
gate graphql.next "$other" COMPLETED
run "$CLONE" pr-merge.sh --wait --interval 1 --max-wait 5
check "exit" 2 "$rc"
holds "waited first" "waiting on o/r#7" "$err"
holds "names the new head" "is not its head commit 01234567" "$err"
lacks "no merge" "$MERGE_CALL" "$calls"

echo "case 7: merged by someone else while --wait waits"
reset; gate graphql.json "$HEAD_OID" IN_PROGRESS; sed -i 's/"CLEAN"/"UNSTABLE"/' "$WORK/graphql.json"
gate graphql.next "$other" COMPLETED; sed -i 's/"state": "OPEN"/"state": "MERGED"/' "$WORK/graphql.next"
run "$CLONE" pr-merge.sh --wait --interval 1 --max-wait 5
check "at another head: exit" 2 "$rc"
holds "at another head: names it" "--wait started on $HEAD_OID, but the head is $other (state MERGED)" "$err"
reset; gate graphql.json "$HEAD_OID" IN_PROGRESS; sed -i 's/"CLEAN"/"UNSTABLE"/' "$WORK/graphql.json"
gate graphql.next "$HEAD_OID" COMPLETED; sed -i 's/"state": "OPEN"/"state": "MERGED"/' "$WORK/graphql.next"
run "$CLONE" pr-merge.sh --wait --interval 1 --max-wait 5
check "at the same head: exit" 0 "$rc"
holds "at the same head: says it merged meanwhile" "merged while waiting for the gate" "$out"

echo "case 8: a commit made in the checkout while --wait waits does not stop the merge"
reset; gate graphql.json "$HEAD_OID" IN_PROGRESS; sed -i 's/"CLEAN"/"UNSTABLE"/' "$WORK/graphql.json"
gate graphql.next "$HEAD_OID" COMPLETED
printf '#!/usr/bin/env bash\ngit -C "%s" commit -q --allow-empty -m later\n' "$CLONE" > "$WORK/bin/sleep"
run "$CLONE" pr-merge.sh --wait --interval 1 --max-wait 5
holds "merges the head the call started on" "pr merge 7 --repo o/r --merge --match-head-commit $HEAD_OID" "$calls"
check "the checkout did move" 1 "$([[ "$(git -C "$CLONE" rev-parse HEAD)" != "$HEAD_OID" ]] && echo 1)"
git -C "$CLONE" reset -q --hard "$HEAD_OID"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/bin/sleep"

echo "case 9: an empty argument is refused, it does not stand for the current branch"
reset
for script in pr-status.sh pr-merge.sh; do
  run "$CLONE" "$script" ""
  check "$script: exit" 2 "$rc"
  holds "$script: message" "empty argument" "$err"
  check "$script: no gh call" "" "$calls"
done

echo "case 10: called right after a push, while GitHub still shows the old head"
mkdir -p "$WORK/remote/github.com/o"
git init -q --bare "$WORK/remote/github.com/o/r.git"
git -C "$CLONE" remote add origin "$WORK/remote/github.com/o/r.git"
git -C "$CLONE" commit -q --allow-empty -m pushed
git -C "$CLONE" push -q origin f
PUSHED="$(git -C "$CLONE" rev-parse HEAD)"
reset
run "$CLONE" pr-merge.sh
check "without --wait: exit" 1 "$rc"
holds "without --wait: the reason is the lagging push" "GitHub has not processed the push" "$err"
lacks "without --wait: no advice to push" "Push or pull" "$err"
lacks "without --wait: no merge" "$MERGE_CALL" "$calls"
reset
run "$CLONE" pr-status.sh --json
check "pr-status.sh names the pushed commit" "$PUSHED" "$(jq -r .next.pushed_head <<<"$out")"
reset; gate graphql.next "$PUSHED" COMPLETED
run "$CLONE" pr-merge.sh -R o/r 7 --wait --interval 1 --max-wait 5
holds "--wait on a named pull request: merges once GitHub shows the pushed head" "pr merge 7 --repo o/r --merge --match-head-commit $PUSHED" "$calls"
reset; gate graphql.next 4444444444444444444444444444444444444444 COMPLETED
run "$CLONE" pr-merge.sh -R o/r 7 --wait --interval 1 --max-wait 5
check "--wait on a named pull request, another push after it: exit" 2 "$rc"
holds "--wait on a named pull request, another push after it: says so" "--wait started on $PUSHED, but the head is 4444444444444444444444444444444444444444" "$err"
lacks "--wait on a named pull request, another push after it: no merge" "$MERGE_CALL" "$calls"
reset; gate graphql.next "$PUSHED" COMPLETED
run "$CLONE" pr-merge.sh --wait --interval 1 --max-wait 5
holds "--wait: merges once GitHub shows the pushed head" "pr merge 7 --repo o/r --merge --match-head-commit $PUSHED" "$calls"
# From the second git ls-remote on, the call fails, so the reads lack stale_head.
cat > "$WORK/bin/git" <<STUB
#!/usr/bin/env bash
if [ "\$1" = ls-remote ]; then [ ! -f "$WORK/asked" ] || exit 128; : > "$WORK/asked"; fi
PATH="\${PATH#"$WORK/bin:"}" exec git "\$@"
STUB
chmod +x "$WORK/bin/git"
reset
run "$CLONE" pr-merge.sh --wait --interval 1 --max-wait 2
rm "$WORK/bin/git"
check "git ls-remote fails during --wait: exit" 75 "$rc"
holds "git ls-remote fails during --wait: waits for the pushed head" "GitHub still shows ${HEAD_OID:0:8}, the head before the push of ${PUSHED:0:8}" "$err$out"
holds "git ls-remote fails during --wait: says what helps when the push was lost" "re-stamp the commit and push again" "$err$out"
lacks "git ls-remote fails during --wait: no merge" "$MERGE_CALL" "$calls"
reset; jq '.data.repository.pullRequest |= (.isInMergeQueue = true | .mergeQueueEntry = {state: "QUEUED", position: 1, estimatedTimeToMerge: null, enqueuedAt: "2026-12-10T00:30:00Z", headCommit: null})' "$WORK/graphql.json" > "$WORK/g.tmp" && mv "$WORK/g.tmp" "$WORK/graphql.json"
run "$CLONE" pr-merge.sh --wait --interval 1 --max-wait 2
check "the old head is in the merge queue: exit" 2 "$rc"
holds "the old head is in the merge queue: not waited for" "is not its head commit" "$err"
for state in MERGED CLOSED; do
  reset; sed -i "s/\"state\": \"OPEN\"/\"state\": \"$state\"/" "$WORK/graphql.json" "$WORK/view.json"
  echo '[]' > "$WORK/list.json"
  run "$CLONE" pr-status.sh --json
  check "$state, later commit pushed: NEXT is none" none "$(jq -r .next.action <<<"$out")"
  check "$state, later commit pushed: no push advised" null "$(jq -r .next.cmd <<<"$out")"
  run "$CLONE" pr-merge.sh --wait --interval 1 --max-wait 2
  holds "$state, later commit pushed, pr-merge.sh --wait: says so at once" "none: PR is $state" "$err"
done
git -C "$CLONE" remote remove origin
git -C "$CLONE" reset -q --hard "$HEAD_OID"

echo "case 11: a tag with the name of the branch"
reset; git -C "$CLONE" tag f
run "$CLONE" pr-merge.sh
check "exit" 0 "$rc"
holds "merges" "pr merge 7 " "$calls"
git -C "$CLONE" tag -d f >/dev/null

if [[ "$fail" -ne 0 ]]; then echo "FAILED"; exit 1; fi
echo "all passed"
