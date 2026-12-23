#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# The commands these scripts print (cmd on NEXT, the refusal of pr-merge.sh)
# are copied and run. Two inputs reach them from outside: the repository in
# -R or in a link, and the branch names of the pull request. A repository with
# a character GitHub and GitLab do not allow in a path is refused before any
# forge call; a branch name, in which git does allow ; $ and quotes, is quoted.
#
# The branch cases RUN the printed command against stubs that log their
# arguments: the branch name has to arrive as one literal argument, and the
# marker file its text would create must not exist.

# The payloads below are literal text and must not expand here.
# shellcheck disable=SC2016

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/skills/git-workflow/scripts"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/refuse" "$WORK/answer" "$WORK/run" "$WORK/cwd"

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

for tool in gh glab; do
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/calls"\nexit 1\n' "$WORK" > "$WORK/refuse/$tool"
done
printf '#!/usr/bin/env bash\nexit 0\n' > "$WORK/refuse/sleep"
for tool in git gh; do
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >> "%s/args"\n[ "$1" = merge-base ] && echo BASE\nexit 0\n' "$WORK" > "$WORK/run/$tool"
done
cat > "$WORK/answer/gh" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    repos/*/rules/branches/*) cat "$WORK/rules.json"; exit 0 ;;
  esac
done
cat "$WORK/graphql.json"
STUB
chmod +x "$WORK"/refuse/* "$WORK"/run/* "$WORK"/answer/*

# refused <script> <args...>: sets rc, err, calls
refused() {
  local script="$1"; shift
  : > "$WORK/calls"
  PATH="$WORK/refuse:$PATH" XDG_CACHE_HOME="$WORK/cache" "$SCRIPTS/$script" "$@" > /dev/null 2> "$WORK/err"
  rc=$?; err=$(cat "$WORK/err"); calls=$(cat "$WORK/calls")
}

echo "case 1: a repository with characters no forge allows is refused before any call"
BADSEG=('x;touch INJ;' 'x$(touch INJ)' 'x`touch INJ`' "x'y" 'x"y' 'x y' 'x|y' 'x&y' 'x>y' $'x\ny')
for seg in "${BADSEG[@]}"; do
  shown=$(printf '%q' "$seg")
  refused pr-status.sh "https://gitlab.example.com/group/$seg/-/merge_requests/7"
  check "MR URL $shown: exit" 2 "$rc"; check "MR URL $shown: no call" "" "$calls"
  refused pr-status.sh -R "gitlab.example.com/group/$seg" 7
  check "-R GitLab $shown: exit" 2 "$rc"; check "-R GitLab $shown: no call" "" "$calls"
  refused pr-status.sh -R "owner/$seg" 7
  check "-R GitHub $shown: exit" 2 "$rc"; check "-R GitHub $shown: no call" "" "$calls"
  refused pr-status.sh "owner/$seg#7"
  check "owner/repo#N $shown: exit" 2 "$rc"; check "owner/repo#N $shown: no call" "" "$calls"
  refused pr-status.sh "https://github.com/owner/$seg/pull/7"
  check "PR URL $shown: exit" 2 "$rc"; check "PR URL $shown: no call" "" "$calls"
done
refused pr-status.sh -R 'gitlab.example.com;touch INJ/group/x' 7
check "a crafted host: exit" 2 "$rc"; check "a crafted host: no call" "" "$calls"

echo "case 2: real repository names pass"
for repo in gitlab.example.com/group/project gitlab.example.com/a/b_c/d.e/f-g gitlab.example.com:8443/_grp/sub/.dot; do
  refused pr-status.sh -R "$repo" 7
  holds "-R $repo reads the project" "projects/" "$calls"
  refused pr-status.sh "https://$repo/-/merge_requests/7"
  holds "MR URL of $repo reads the project" "projects/" "$calls"
done
refused pr-status.sh -R owner/.github 7
holds "-R owner/.github reads the pull request" "name=.github" "$calls"

echo "case 3: the refusal of pr-merge.sh quotes the argument it repeats"
cat > "$WORK/run/pr-status.sh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$WORK/args"
STUB
chmod +x "$WORK/run/pr-status.sh"
# printed_status: run the "pr-status.sh ..." part of the refusal, as a reader would
printed_status() {
  local line="${err#*Read the gate with }"
  line="${line%% and run the cmd it prints*}"
  : > "$WORK/args"
  ( cd "$WORK/cwd" && PATH="$WORK/run:$PATH" bash -c "$line" ) > /dev/null 2>&1
}
BADURL='https://gitlab.example.com/group/x;touch${IFS}INJ;/-/merge_requests/7'
refused pr-merge.sh "$BADURL"
check "MR URL: exit" 2 "$rc"; check "MR URL: no call" "" "$calls"
printed_status
check "MR URL: arrives as one argument" "$BADURL" "$(cat "$WORK/args")"
refused pr-merge.sh -R 'gitlab.example.com/group/x;touch${IFS}INJ;' 7
check "-R: exit" 2 "$rc"; check "-R: no call" "" "$calls"
printed_status
check "-R: arrives as one argument" "$(printf '%s\n' -R 'gitlab.example.com/group/x;touch${IFS}INJ;' 7)" "$(cat "$WORK/args")"
refused pr-merge.sh -R gitlab.example.com/group/x
holds "-R without a number keeps the placeholder" "pr-status.sh -R gitlab.example.com/group/x <iid> and" "$err"
check "nothing was injected" "" "$(ls "$WORK/cwd")"

# fixture <merge state> <base> <head> <signed: true|false> <required contexts, JSON list>
fixture() {
  python3 - "$WORK" "$@" <<'PY'
import json, sys
work, state, base, head_ref, signed, required = sys.argv[1:7]
head = "deadbeefcafe"
ctx = [{"context": c} for c in json.loads(required)]
json.dump([{"type": "required_status_checks", "parameters": {"required_status_checks": ctx}}],
          open(work + "/rules.json", "w"))
run = {"__typename": "CheckRun", "name": "build", "conclusion": "SUCCESS", "status": "COMPLETED",
       "detailsUrl": "u", "startedAt": "2026-12-10T00:30:00Z"}
json.dump({"data": {"viewer": {"login": "someone"}, "repository": {
    "nameWithOwner": "o/r",
    "mergeCommitAllowed": True, "rebaseMergeAllowed": False, "squashMergeAllowed": False,
    "pullRequest": {
        "number": 1, "title": "t", "state": "OPEN", "isDraft": False,
        "mergeable": "MERGEABLE", "mergeStateStatus": state, "reviewDecision": "APPROVED",
        "author": {"login": "someone", "__typename": "User"},
        "baseRefName": base, "headRefName": head_ref, "headRefOid": head, "isCrossRepository": False,
        "comments": {"nodes": []}, "reviewRequests": {"nodes": []}, "reviewThreads": {"nodes": []},
        "reviews": {"nodes": [{"author": {"login": "rev"}, "state": "APPROVED",
                               "commit": {"oid": head}, "body": ""}]},
        "commits": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": {
            "state": "SUCCESS", "contexts": {"pageInfo": {"hasNextPage": False}, "nodes": [run]}}}}]},
        "allCommits": {"nodes": [{"commit": {"oid": head, "parents": {"totalCount": 1},
                                             "signature": {"isValid": signed == "true"}}}]},
    }}}}, open(work + "/graphql.json", "w"))
PY
}
cmd_of() {
  local want="$1" json
  json=$(PATH="$WORK/answer:$PATH" XDG_CACHE_HOME="$WORK/cache" "$SCRIPTS/pr-status.sh" -R o/r 1 --json)
  check "NEXT is $want" "$want" "$(jq -r .next.action <<<"$json")"
  cmd=$(jq -r '.next.cmd // ""' <<<"$json")
}
run_cmd() {
  : > "$WORK/args"
  ( cd "$WORK/cwd" && PATH="$WORK/run:$PATH" bash -c "$cmd" ) > /dev/null 2>&1
  args=$(cat "$WORK/args")
}

for EVIL in 'b;touch${IFS}INJ' 'b$(touch${IFS}INJ)' 'b`touch${IFS}INJ`' "b';touch\${IFS}INJ;'"; do
  echo "case 4: branch name $EVIL"
  fixture BEHIND "$EVIL" f true '["build"]'
  cmd_of rebase; run_cmd
  holds "rebase: fetches the branch by its literal name" $'\n'"$EVIL:refs/remotes/origin/$EVIL"$'\n' "$args"
  holds "rebase: rebases onto its literal name" $'\n'"origin/$EVIL"$'\n' "$args"
  fixture BLOCKED "$EVIL" f false '["build"]'
  cmd_of fix-signatures; run_cmd
  holds "fix-signatures: merge-base gets the literal name" $'\n'"origin/$EVIL"$'\n' "$args"
  fixture BLOCKED main "$EVIL" true '["build","never reported"]'
  cmd_of await-checks; run_cmd
  holds "await-checks: --branch gets the literal head name" $'\n'"--branch"$'\n'"$EVIL"$'\n' "$args"
  check "nothing was injected" "" "$(ls "$WORK/cwd")"
done

echo "case 5: a plain branch name stays unquoted"
fixture BEHIND release/1.2 f true '["build"]'
cmd_of rebase
check "rebase command" "git fetch origin release/1.2:refs/remotes/origin/release/1.2 && git rebase origin/release/1.2 && git push --force-with-lease" "$cmd"

if [[ "$fail" -ne 0 ]]; then echo "FAILED"; exit 1; fi
echo "all passed"
