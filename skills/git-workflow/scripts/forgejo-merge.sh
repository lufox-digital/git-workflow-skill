#!/usr/bin/env bash
# forgejo-merge.sh — merge a Forgejo/Gitea pull request locally, with the
# merger's signature, after the checks the merge button would run.
#
# Why this exists: Forgejo's merge button and "fj pr merge" create the merge
# commit on the server, unsigned or signed with the server's key. A local
# "git merge -S" signs it with yours, but a push skips every check the button
# runs: the branch rule's approvals and required status checks are evaluated
# for merges through the UI or API only (routers/private/hook_pre_receive.go).
# This script runs those checks first and stops on the first that fails.
#
# Usage:
#   forgejo-merge.sh [--remote NAME] -R OWNER/REPO N
#   forgejo-merge.sh [--remote NAME] --check-merged -R OWNER/REPO N
#
#   -R OWNER/REPO    the repository on the Forgejo instance
#   N                the pull request number
#   --remote NAME    the git remote that points at that repository
#                    (default origin); run the script inside a clone of it
#   --check-merged   merge nothing: report whether the PR's current head is in
#                    its base branch (exit 0 yes, 1 no, 3 unknown because the
#                    commit is not in this clone, e.g. a shallow one)
#
# Environment: FORGEJO_URL (e.g. https://forgejo.example.org) and
# FORGEJO_TOKEN (read access to the repository; the push uses your git
# credentials). Needs curl, jq and git.
#
# Gates, in order; each one that fails prints why and exits 1 before anything
# reaches the server:
#   1. the PR is open; its head SHA and target branch are read once
#   2. you may push to the target branch (user_can_push of its branch rule)
#   3. the combined status on the head SHA is "success" (an empty state, i.e.
#      no CI reported at all, is refused too)
#   4. every context the branch rule requires reported, and each match is
#      "success" (patterns are globs; a pattern with {a,b} stops the script)
#   5. at least max(required_approvals, 1) official, non-dismissed, non-stale
#      approvals on the head SHA, and no official change request
#   6. the fetched PR head equals the SHA the gates checked
#   7. every PR commit carries a good signature (%G? is G or U)
#   8. the merge itself has no conflict
#   9. right before the push, the PR is still open on the same head and base
#
# Statuses and reviews are read as one page of 50; a full page stops the
# script, because a later page could hold a failure or a change request.
#
# Exit codes: 0 merged and pushed, 1 a gate refused, 2 usage error. Any other
# code comes from curl or git, whose message is printed above it.

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH

set -euo pipefail

# --version: see pr-sweep.sh. The version is read from the SKILL.md next to
# the script, and the path says which copy answered.
skill_version() {
    local here skill v
    here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    skill="$here/../SKILL.md"
    v="unknown"
    if [ -f "$skill" ]; then
        v="$(awk '/^[ \t]*version:/ {
                 s = $0
                 sub(/^[ \t]*version:[ \t]*/, "", s)
                 gsub(/[\042\047]/, "", s)
                 gsub(/[ \t\r]+$/, "", s)
                 if (s != "") { print s; exit }
             }' "$skill" 2>/dev/null)" || v=""
        [ -n "$v" ] || v="unknown"
    fi
    printf '%s %s\n' "$(basename "${BASH_SOURCE[0]}")" "$v"
    printf 'path: %s/%s\n' "$here" "$(basename "${BASH_SOURCE[0]}")"
}

die() { printf 'forgejo-merge: %s\n' "$1" >&2; exit 2; }
refuse() { printf 'forgejo-merge: %s\n' "$1" >&2; exit 1; }
need() { [ $# -ge 2 ] && [ -n "${2:-}" ] || die "$1 requires a value"; }

REPO=""; N=""; REMOTE=origin; CHECK_MERGED=""
while [ $# -gt 0 ]; do
    case "$1" in
        -R) need "$@"; REPO="$2"; shift 2 ;;
        --remote) need "$@"; REMOTE="$2"; shift 2 ;;
        --check-merged) CHECK_MERGED=1; shift ;;
        --version) skill_version; exit 0 ;;
        -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
        -*) die "unknown flag: $1" ;;
        *) [ -z "$N" ] || die "one PR number only (got '$N' and '$1')"
           N="$1"; shift ;;
    esac
done

[ -n "$REPO" ] && [ -n "$N" ] || die "usage: forgejo-merge.sh [--remote NAME] [--check-merged] -R OWNER/REPO N"
[[ $REPO =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]] || die "-R takes OWNER/REPO (got '$REPO')"
case "$N" in ''|*[!0-9]*) die "the PR number must be a whole number (got '$N')" ;; esac
[ -n "${FORGEJO_URL:-}" ] || die "FORGEJO_URL is not set"
[ -n "${FORGEJO_TOKEN:-}" ] || die "FORGEJO_TOKEN is not set"
git rev-parse --git-dir >/dev/null 2>&1 || die "run the script inside a clone of $REPO"
git remote get-url "$REMOTE" >/dev/null 2>&1 || die "no git remote named '$REMOTE'"

api="${FORGEJO_URL%/}/api/v1/repos/$REPO"
auth="Authorization: token $FORGEJO_TOKEN"
page=50

if [ -n "$CHECK_MERGED" ]; then
    pr=$(curl -fsS -H "$auth" "$api/pulls/$N")
    sha=$(jq -er '.head.sha' <<<"$pr")
    base=$(jq -er '.base.ref' <<<"$pr")
    git fetch -q "$REMOTE" "+refs/heads/$base:refs/remotes/$REMOTE/$base"
    rc=0; git merge-base --is-ancestor "$sha" "$REMOTE/$base" 2>/dev/null || rc=$?
    case $rc in
        0) echo "head $sha is in $base"; exit 0 ;;
        1) echo "head $sha is NOT in $base"; exit 1 ;;
        *) echo "unknown: $sha is not in this clone (shallow? run git fetch --unshallow)"; exit 3 ;;
    esac
fi

# Gate 1: the PR is open; take its head SHA and target branch.
pr=$(curl -fsS -H "$auth" "$api/pulls/$N")
jq -e '.state == "open" and (.merged | not)' <<<"$pr" >/dev/null \
    || refuse "PR $N is not open"
sha=$(jq -er '.head.sha' <<<"$pr")
base=$(jq -er '.base.ref' <<<"$pr")

# Gate 2: the branch rule that applies to $base, as the server resolves it.
branch=$(curl -fsS -H "$auth" "$api/branches/$base")
jq -e '.user_can_push' <<<"$branch" >/dev/null \
    || refuse "you may not push to $base"

# Gate 3: every reported status on the head SHA is green.
combined=$(curl -fsS -H "$auth" "$api/commits/$sha/status?limit=$page")
[ "$(jq '.statuses | length' <<<"$combined")" -lt "$page" ] \
    || refuse "$page or more statuses: this script reads one page only"
jq -e '.state == "success"' <<<"$combined" >/dev/null \
    || refuse "CI on $sha is not green (state: $(jq -r '.state // "none"' <<<"$combined"))"

# Gate 4: every context the rule requires reported success.
while IFS= read -r pat; do
    [ -n "$pat" ] || continue
    case $pat in *'{'*) refuse "required pattern '$pat' uses {a,b}, which bash does not match like Forgejo: check it by hand" ;; esac
    found=
    while IFS=$'\t' read -r state ctx; do
        # shellcheck disable=SC2053  # $pat unquoted on purpose: glob match
        [[ $ctx == $pat ]] || continue
        found=1
        [ "$state" = success ] || refuse "required check '$ctx' is $state"
    done < <(jq -r '.statuses[] | "\(.status)\t\(.context)"' <<<"$combined")
    [ -n "$found" ] || refuse "required check '$pat' did not report"
done < <(jq -r 'if .enable_status_check then .status_check_contexts[]? else empty end' <<<"$branch")

# Gate 5: enough official approvals on the head SHA, no official change request.
need_approvals=$(jq '[.required_approvals // 0, 1] | max' <<<"$branch")
reviews=$(curl -fsS -H "$auth" "$api/pulls/$N/reviews?limit=$page")
[ "$(jq length <<<"$reviews")" -lt "$page" ] \
    || refuse "$page or more reviews: this script reads one page only"
jq -e --arg sha "$sha" --argjson need "$need_approvals" '
    [.[] | select(.official and (.dismissed | not))] as $o
    | ($o | map(select(.state == "REQUEST_CHANGES")) | length) == 0
      and ($o | map(select(.state == "APPROVED" and (.stale | not)
                           and .commit_id == $sha)) | length) >= $need' \
    <<<"$reviews" >/dev/null \
    || refuse "needs $need_approvals official approval(s) on $sha and no change request"

# Merge the exact head in a throwaway worktree. The trap is set only after
# "git worktree add" succeeded, so it never removes a worktree it did not make.
git fetch -q "$REMOTE" "+refs/heads/$base:refs/remotes/$REMOTE/$base"
wt=$(mktemp -d "${TMPDIR:-/tmp}/forgejo-merge-pr-$N.XXXXXX")
git worktree add -q --detach "$wt" "$REMOTE/$base" || { rmdir "$wt"; exit 1; }
trap 'git worktree remove --force "$wt"' EXIT

# Gate 6: the head the gates checked. Read FETCH_HEAD right after the fetch:
# every later fetch overwrites it.
git -C "$wt" fetch -q "$REMOTE" "pull/$N/head"
head=$(git -C "$wt" rev-parse FETCH_HEAD)
[ "$head" = "$sha" ] \
    || refuse "PR head moved since the gates read it: run the script again"

# Gate 7: the PR's own commits. "git merge -S" signs only the merge commit.
sigs=$(git -C "$wt" log --format='%H %G?' "$REMOTE/$base..$head")
[ -n "$sigs" ] || refuse "nothing to merge: $sha is already in $base"
if bad=$(grep -Ev ' [GU]$' <<<"$sigs"); then
    printf '%s\n' "$bad" >&2
    refuse "the commits above are unsigned or their signature is not verified: ask before merging"
fi

# Gate 8: the merge itself.
if ! git -C "$wt" merge -q --no-ff -S --signoff -m "Merge pull request #$N from $REPO" "$head"; then
    if [ -n "$(git -C "$wt" diff --name-only --diff-filter=U)" ]; then
        msg="merge conflict: ask the PR author to update the branch"
    else
        msg="merge failed before a conflict: see git's error above"
    fi
    git -C "$wt" merge --abort 2>/dev/null || true
    refuse "$msg"
fi
git -C "$wt" log --show-signature -1

# Gate 9: right before the push, the PR must still be open on the same head
# and base. A change between this read and the push itself goes unseen.
jq -e --arg sha "$sha" --arg base "$base" \
    '.state == "open" and (.merged | not) and .head.sha == $sha and .base.ref == $base' \
    <<<"$(curl -fsS -H "$auth" "$api/pulls/$N")" >/dev/null \
    || refuse "PR changed during the merge: run the script again"

git -C "$wt" push -q "$REMOTE" "HEAD:refs/heads/$base"
echo "merged PR $N into $base; run with --check-merged later to see whether Forgejo marks it merged"
