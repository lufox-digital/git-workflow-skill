#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# pr-status.sh takes the pull request as a number, as owner/repo#N, as a
# GitHub pull request URL, or as a GitLab merge request URL. The last three
# name the repository too. Before this, "pr-status.sh owner/repo#358" handed
# the whole string to GraphQL as the PR number and died with "Variable $pr of
# type Int! was provided invalid value", naming the gate of
# "owner/repo#owner/repo#358".
#
# A reference whose repository differs from -R exits 2 and names both; any
# other non-numeric argument exits 2 and lists the accepted forms, before a
# single forge call. pr-merge.sh passes its argument to pr-status.sh, so the
# GitHub forms work there too; a GitLab merge request URL is refused by
# pr-merge.sh before anything is called, as -R host/group/project is, and the
# merge command a --dry-run prints names the number and repository that
# pr-status.sh resolved.
#
# gh and glab are stubs that log their arguments and fail: what matters here
# is which repository and number the first read asks for.

set -uo pipefail
unset GH_HOST

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/skills/git-workflow/scripts"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STUB="$WORK/bin"
mkdir -p "$STUB"

fail=0
check() {
  local label="$1" want="$2" got="$3"
  if [[ "$want" == "$got" ]]; then echo "  ok   $label"
  else echo "  FAIL $label: expected '$want', got '$got'"; fail=1; fi
}
says() {
  local label="$1" needle="$2" text="$3"
  if [[ "$text" == *"$needle"* ]]; then echo "  ok   $label"
  else echo "  FAIL $label: output does not contain '$needle'"; fail=1; fi
}
lacks() {
  local label="$1" needle="$2" text="$3"
  if [[ "$text" != *"$needle"* ]]; then echo "  ok   $label"
  else echo "  FAIL $label: output contains '$needle'"; fail=1; fi
}

# Both stubs log every call and fail; glab answers "config get host" empty,
# as an unconfigured glab does.
for tool in gh glab; do
  cat > "$STUB/$tool" <<STUBEOF
#!/usr/bin/env bash
if [ "\$1 \$2 \$3" = "config get host" ]; then exit 0; fi
printf '%s\n' "\$*" >> "$WORK/$tool.log"
echo "$tool stub: no answer" >&2
exit 1
STUBEOF
done
printf '#!/usr/bin/env bash\nexit 0\n' > "$STUB/sleep"
chmod +x "$STUB/gh" "$STUB/glab" "$STUB/sleep"

# run <script> <args…>: sets rc, err, ghlog, glablog
run() {
  local script="$1"; shift
  : > "$WORK/gh.log"; : > "$WORK/glab.log"
  PATH="$STUB:$PATH" XDG_CACHE_HOME="$WORK/cache" \
    "$SCRIPTS/$script" "$@" >/dev/null 2>"$WORK/err"
  rc=$?
  err=$(cat "$WORK/err"); ghlog=$(cat "$WORK/gh.log"); glablog=$(cat "$WORK/glab.log")
}

github_read() { # <label> <owner> <name> <number>
  local label="$1" owner="$2" name="$3" number="$4"
  says  "$label: GraphQL asks for owner $owner" "owner=$owner" "$ghlog"
  says  "$label: GraphQL asks for repository $name" "name=$name" "$ghlog"
  says  "$label: GraphQL asks for number $number" "pr=$number " "$ghlog"
  lacks "$label: the repository is not looked up from the checkout" "repo view" "$ghlog"
  says  "$label: the failed read names $owner/$name#$number" "for $owner/$name#$number;" "$err"
}

echo "case 1: owner/repo#N (the observed failure)"
run pr-status.sh lufox-digital/jira-skill#358
github_read "owner/repo#N" lufox-digital jira-skill 358
lacks "owner/repo#N: never reaches GraphQL as the number" "invalid value" "$err"

echo "case 1b: an owner with an underscore, as enterprise-managed accounts have"
run pr-status.sh jdoe_acme/jira-skill#358
github_read "owner with underscore" jdoe_acme jira-skill 358
run pr-status.sh https://github.com/jdoe_acme/jira-skill/pull/358
github_read "URL, owner with underscore" jdoe_acme jira-skill 358

echo "case 2: a GitHub pull request URL, bare and with a trailing path"
for u in https://github.com/lufox-digital/jira-skill/pull/358 \
         https://github.com/lufox-digital/jira-skill/pull/358/files \
         https://github.com/lufox-digital/jira-skill/pull/358/ \
         "https://github.com/lufox-digital/jira-skill/pull/358#discussion_r1" \
         "https://github.com/lufox-digital/jira-skill/pull/358/files?w=1"; do
  run pr-status.sh "$u"
  github_read "$u" lufox-digital jira-skill 358
done

echo "case 3: a plain number still reads the -R repository"
run pr-status.sh -R lufox-digital/jira-skill 358
github_read "plain number" lufox-digital jira-skill 358

echo "case 4: -R naming the same repository is accepted, in any case"
run pr-status.sh -R lufox-digital/jira-skill lufox-digital/jira-skill#358
github_read "-R same" lufox-digital jira-skill 358
run pr-status.sh -R Lufox-Digital/Jira-Skill https://github.com/lufox-digital/jira-skill/pull/358
says "-R same, other case: reads the PR" "pr=358 " "$ghlog"

echo "case 5: -R naming another repository exits 2 and names both"
run pr-status.sh -R lufox-digital/other lufox-digital/jira-skill#358
check "exit status" "2" "$rc"
says  "names -R" "lufox-digital/other" "$err"
says  "names the reference" "lufox-digital/jira-skill" "$err"
check "no forge call" "" "$ghlog"
run pr-status.sh https://github.com/lufox-digital/jira-skill/pull/358 --repo lufox-digital/other
check "URL before --repo: exit status" "2" "$rc"
says  "URL before --repo: names both" "lufox-digital/other" "$err"
check "URL before --repo: no forge call" "" "$ghlog"

echo "case 6: a GitLab merge request URL reads that project with glab"
for u in https://gitlab.example.com/group/sub/project/-/merge_requests/7 \
         https://gitlab.example.com/group/sub/project/-/merge_requests/7/diffs \
         "https://gitlab.example.com/group/sub/project/-/merge_requests/7?tab=pipelines"; do
  run pr-status.sh "$u"
  says  "$u: reads the merge request" "projects/group%2Fsub%2Fproject/merge_requests/7" "$glablog"
  says  "$u: asks gitlab.example.com" "--hostname gitlab.example.com" "$glablog"
  check "$u: gh never called" "" "$ghlog"
done
run pr-status.sh -R gitlab.example.com/group/sub/project https://gitlab.example.com/group/sub/project/-/merge_requests/7
says  "-R same GitLab project: reads it" "projects/group%2Fsub%2Fproject/merge_requests/7" "$glablog"
run pr-status.sh -R gitlab.example.com/group/other https://gitlab.example.com/group/sub/project/-/merge_requests/7
check "-R another GitLab project: exit status" "2" "$rc"
says  "-R another GitLab project: names -R" "gitlab.example.com/group/other" "$err"
says  "-R another GitLab project: names the reference" "gitlab.example.com/group/sub/project" "$err"
check "-R another GitLab project: no forge call" "" "$glablog$ghlog"

echo "case 7: anything else non-numeric exits 2 with the accepted forms, before any forge call"
for bad in abc "#358" lufox-digital/jira-skill "lufox-digital/jira-skill#x" "a/b/c#3" \
           https://github.com/lufox-digital/jira-skill/issues/358 \
           https://github.com/lufox-digital/jira-skill/pull/ \
           https://example.com/lufox-digital/jira-skill/pull/358 \
           https://gitlab.example.com/project/-/merge_requests/7 \
           "12a"; do
  run pr-status.sh -R lufox-digital/jira-skill "$bad"
  check "'$bad': exit status" "2" "$rc"
  says  "'$bad': names the argument" "$bad" "$err"
  says  "'$bad': lists owner/repo#N" "owner/repo#N" "$err"
  says  "'$bad': lists the GitHub URL" "https://github.com/owner/repo/pull/N" "$err"
  says  "'$bad': lists the GitLab URL" "/-/merge_requests/N" "$err"
  check "'$bad': no forge call" "" "$ghlog$glablog"
done

echo "case 8: pr-merge.sh passes the GitHub forms on to pr-status.sh"
run pr-merge.sh lufox-digital/jira-skill#358 --dry-run
github_read "pr-merge owner/repo#N" lufox-digital jira-skill 358
check "pr-merge owner/repo#N: exit status" "2" "$rc"
run pr-merge.sh https://github.com/lufox-digital/jira-skill/pull/358/files --dry-run
github_read "pr-merge URL" lufox-digital jira-skill 358
run pr-merge.sh -R lufox-digital/other lufox-digital/jira-skill#358 --dry-run
check "pr-merge -R another repository: exit status" "2" "$rc"
says  "pr-merge -R another repository: names both" "lufox-digital/other" "$err"
check "pr-merge -R another repository: no forge call" "" "$ghlog"

echo "case 9: pr-merge.sh refuses a GitLab merge request URL before any call"
run pr-merge.sh https://gitlab.example.com/group/sub/project/-/merge_requests/7 --dry-run
check "exit status" "2" "$rc"
says  "says GitHub only" "GitHub pull requests only" "$err"
says  "names the read command" "pr-status.sh https://gitlab.example.com/group/sub/project/-/merge_requests/7" "$err"
check "no forge call" "" "$ghlog$glablog"

echo "case 10: pr-merge.sh --dry-run builds the merge command from the repository and number pr-status.sh resolved"
# pr-status.sh is resolved next to pr-merge.sh, so the script is copied beside
# a pr-status.sh stub that logs its arguments and answers merge.
MDIR="$WORK/merge"
mkdir -p "$MDIR"
cp "$SCRIPTS/pr-merge.sh" "$MDIR/pr-merge.sh"
cat > "$MDIR/pr-status.sh" <<STATUS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$MDIR/status.log"
cat <<'JSON'
{"repo": "lufox-digital/jira-skill", "number": 358, "queue_active": false, "queue_entry": null,
 "state": "OPEN", "merge_methods": ["merge"], "head": "feature/x", "base": "main",
 "cross_repository": false, "next": {"action": "merge", "why": "clean", "method": "--merge"}}
JSON
STATUS
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/gh.log"\nexit 0\n' "$WORK" > "$MDIR/gh"
chmod +x "$MDIR/pr-merge.sh" "$MDIR/pr-status.sh" "$MDIR/gh"
: > "$WORK/gh.log"
out=$(PATH="$MDIR:$PATH" "$MDIR/pr-merge.sh" lufox-digital/jira-skill#358 --dry-run 2>"$WORK/err"); rc=$?
check "exit status" "0" "$rc"
says  "pr-status.sh gets the reference as given" "lufox-digital/jira-skill#358 --json" "$(cat "$MDIR/status.log")"
says  "the merge command names the number" "pr merge 358 " "$out"
says  "the merge command names the repository" "lufox-digital/jira-skill" "$out"
lacks "the merge command does not carry the reference" "#358" "$out"
lacks "dry-run merges nothing" "pr merge" "$(cat "$WORK/gh.log")"

echo "case 11: a query or fragment that looks like a GitLab route does not change the forge"
for u in "https://github.com/lufox-digital/jira-skill/pull/358?return_to=/-/merge_requests/9" \
         "https://github.com/lufox-digital/jira-skill/pull/358#/-/merge_requests/9" \
         "https://github.com/lufox-digital/jira-skill/pull/358/files?return_to=/-/merge_requests/9"; do
  run pr-merge.sh "$u" --dry-run
  github_read "pr-merge $u" lufox-digital jira-skill 358
done
run pr-merge.sh "https://gitlab.example.com/group/project/-/merge_requests/7?x=/pull/9" --dry-run
says  "a GitLab URL with a query is still refused" "GitHub pull requests only" "$err"
check "a GitLab URL with a query: no forge call" "" "$ghlog$glablog"

echo "case 12: a github.com URL is read on github.com, whatever host gh would pick"
URL=https://github.com/lufox-digital/jira-skill/pull/358
# The gh stub of this case logs the host it is told to use.
cat > "$STUB/gh" <<STUBEOF
#!/usr/bin/env bash
printf '%s host=%s\\n' "\$*" "\${GH_HOST-unset}" >> "$WORK/gh.log"
exit 1
STUBEOF
for script in pr-status.sh pr-merge.sh; do
  for host in enterprise.example.com 'x;y'; do
    export GH_HOST="$host"
    run "$script" "$URL"
    check "$script, GH_HOST=$host: exit status" "2" "$rc"
    says  "$script, GH_HOST=$host: names both hosts" "names github.com, but GH_HOST is $(printf %q "$host")" "$err"
    check "$script, GH_HOST=$host: no forge call" "" "$ghlog$glablog"
  done
  export GH_HOST=GitHub.com
  run "$script" "$URL"
  says  "$script, GH_HOST in other case: reads the PR" "pr=358 " "$ghlog"
  unset GH_HOST
  run "$script" "$URL"
  says  "$script, GH_HOST unset: pinned to github.com" "host=github.com" "$ghlog"
  lacks "$script, GH_HOST unset: no call without the host" "host=unset" "$ghlog"
  export GH_HOST=enterprise.example.com
  run "$script" lufox-digital/jira-skill#358
  says  "$script, owner/repo#N keeps the host of gh" "host=enterprise.example.com" "$ghlog"
  run "$script" -R lufox-digital/jira-skill 358
  says  "$script, a number keeps the host of gh" "host=enterprise.example.com" "$ghlog"
  unset GH_HOST
done
export GH_HOST=enterprise.example.com
run pr-status.sh https://gitlab.example.com/group/project/-/merge_requests/7
says  "GH_HOST does not touch a GitLab URL" "projects/group%2Fproject/merge_requests/7" "$glablog"
unset GH_HOST

echo "case 14: a second positional argument is refused (owner/repo 123 without -R would read the checkout)"
for script in pr-status.sh pr-merge.sh; do
  for second in 123 lufox-digital/jira-skill#358; do
    run "$script" lufox-digital/jira-skill "$second"
    check "$script lufox-digital/jira-skill $second: exit status" "2" "$rc"
    says  "$script lufox-digital/jira-skill $second: names both" "got lufox-digital/jira-skill and $second" "$err"
    check "$script lufox-digital/jira-skill $second: no forge call" "" "$ghlog$glablog"
  done
done

echo "case 13: pr-merge.sh makes its own gh calls on the host of the URL too"
cp "$STUB/gh" "$MDIR/gh"
: > "$WORK/gh.log"
PATH="$MDIR:$PATH" "$MDIR/pr-merge.sh" "$URL" > /dev/null 2>&1
ghlog=$(cat "$WORK/gh.log")
says  "its gh calls carry github.com" "host=github.com" "$ghlog"
lacks "none goes to the default host of gh" "host=unset" "$ghlog"

if [[ "$fail" -ne 0 ]]; then echo "FAILED"; exit 1; fi
echo "all passed"
