#!/usr/bin/env bash
# pr-merge.sh — merge a pull request with the method the repository allows,
# and only when the merge gate is actually open.
#
# Why this exists: `gh pr merge --merge --delete-branch` is wrong in several
# repository configurations and gives no useful error until it fails. Two of
# them answer with a message; the other two are silent. A repo
# with `allow_merge_commit: false` answers "Merge commits are not allowed on
# this repository"; a repo with a merge queue answers "Cannot use --delete-branch
# when merge queue enabled". Hand-rolling the detection per call site is how a
# 54-repository rollout hit both, three times each. The silent two are a fork
# head, which is not ours to delete, and a branch another open pull request is
# based on, whose deletion closes that pull request. pr-status.sh already knows
# most of the answer — this reads it instead of guessing.
#
# Squash is never used: it discards atomic commits and their signatures.
#
# Usage:
#   pr-merge.sh                       # PR for the current branch: prints which
#                                     # one that is, and refuses (exit 2) when
#                                     # it is open and the local branch or HEAD
#                                     # is not its head branch and commit
#   pr-merge.sh 123
#   pr-merge.sh -R owner/repo 123
#   pr-merge.sh owner/repo#123        # or https://github.com/owner/repo/pull/123,
#                                     # resolved by pr-status.sh; a GitLab
#                                     # merge request URL is refused
#   pr-merge.sh -R owner/repo 123 --dry-run   # print the command, run nothing
#   pr-merge.sh -R owner/repo 123 --retarget-stacked
#                                     # the repository deletes merged head
#                                     # branches itself (delete_branch_on_merge)
#                                     # and open pull requests are based on
#                                     # this one's head branch: retarget them
#                                     # to this pull request's base first, then
#                                     # merge. Without the flag the merge is
#                                     # refused (exit 2) with the commands.
#   pr-merge.sh -R owner/repo 123 --accept-step-failures
#                                     # a green check carries a failure
#                                     # annotation: a step under
#                                     # continue-on-error failed. The operator
#                                     # has read the run and accepts it.
#                                     # Without the flag the merge is refused
#                                     # (exit 2) with each check and message,
#                                     # with --wait at the first read that
#                                     # shows it.
#   pr-merge.sh -R owner/repo 123 --match-head SHA
#                                     # merge only while SHA (40 characters) is
#                                     # the head of the pull request; any other
#                                     # head is refused (exit 2) before anything
#                                     # is posted or waited for, and GitHub
#                                     # gets the SHA with the merge call, so a
#                                     # push in between is refused as well.
#                                     # pr-sweep.sh passes the one head it may
#                                     # merge.
#   pr-merge.sh -R owner/repo 123 --self-reviewed
#                                     # the review the gate demands is one an
#                                     # exhausted Copilot quota (or two failed
#                                     # reviews on this head) makes
#                                     # unsatisfiable, and the operator has
#                                     # reviewed the diff instead: post the
#                                     # on-the-record `Self-review: <head-sha>`
#                                     # attestation comment as the PR author,
#                                     # then merge. Refused whenever a live
#                                     # review path still exists, and whenever
#                                     # the authenticated gh user is not the
#                                     # PR author (#203).
#   pr-merge.sh -R owner/repo 123 --wait [--interval 20] [--max-wait 3600]
#                                     # stay instead of returning early, for at
#                                     # most --max-wait seconds in total (plus
#                                     # one read), reading every --interval:
#                                     # - while the gate answers a waiting step
#                                     #   (wait, await-review, await-checks,
#                                     #   await-capacity), re-read it until it
#                                     #   answers merge, then merge; the same
#                                     #   for request-review while the checks
#                                     #   have not settled (checks_settled
#                                     #   false), as pr-status.sh --watch does,
#                                     #   and for rules-unavailable until the
#                                     #   read has failed 5 times in a row;
#                                     # - on a merge queue, until the entry has
#                                     #   merged or left the queue, also for an
#                                     #   entry that was queued before this
#                                     #   call (it is not enqueued again);
#                                     # - on a merge queue, while the head
#                                     #   conflicts with the head of an entry
#                                     #   (see below), until that entry has left
#                                     #   the queue. When it merged, the call
#                                     #   ends (exit 1): rebase first;
#                                     # - while the gate answers merge, but the
#                                     #   draft state ended less than
#                                     #   PR_MERGE_CODERABBIT_START_MAX seconds
#                                     #   ago (default 120) and CodeRabbit,
#                                     #   which starts only then, has no result
#                                     #   for the head yet. Without --wait one
#                                     #   line on stderr says so.
#                                     # One line on stderr names pr-sweep.sh when
#                                     # the same program runs other --wait calls.
#                                     # The call is bound to the head of the
#                                     # first read as with --match-head, or,
#                                     # when that read still shows the head
#                                     # before a push from this checkout, to
#                                     # the pushed commit. A push while the
#                                     # gate is waited for ends the call
#                                     # (exit 2).
#                                     # With --dry-run nothing is waited for.
#   pr-merge.sh -R owner/repo 123 --wait --request-coderabbit
#                                     # also wait out a CodeRabbit rate limit:
#                                     # when the gate answers request-review
#                                     # with no review on the head while
#                                     # CodeRabbit refused THIS head as rate
#                                     # limited and its notice names the
#                                     # reset, wait until that time plus
#                                     # PR_MERGE_CODERABBIT_MARGIN seconds
#                                     # (default 60), reading the gate every
#                                     # max(--interval, 120 s), post ONE
#                                     # `@coderabbitai review` comment for the
#                                     # head, and keep waiting while that review
#                                     # runs; merge when the gate opens. Nothing
#                                     # is posted while a check runs or is red,
#                                     # when a request made after the reset is
#                                     # not refused by CodeRabbit, when the
#                                     # reset lies past --max-wait, nor on a
#                                     # draft (a draft is not merged; that is
#                                     # reported). Refused again
#                                     # at the same reset: exit 1.
#                                     # Only with --wait. pr-status.sh itself
#                                     # never posts; this flag is the one place
#                                     # the request is written.
#
# On a merge queue the head is first merged with the head of each entry by
# `git merge-tree`, which touches no working tree. On a conflict nothing is
# enqueued, and the output names the other pull request and the files. A check
# that cannot run stops nothing: one line on stderr says what was not checked.
# Its git calls take at most PR_MERGE_QUEUE_CHECK_MAX seconds (default 60). Two
# calls that run at the same time do not see each other's pull request: queue
# them one after the other, or use pr-sweep.sh, which does that.
#
# Commits that name an AI agent, on a repository whose owner wants none, are
# listed in a warning on stderr; the merge goes on. The owners are configured
# as for pr-status.sh (PR_STATUS_NO_AGENT_ATTRIBUTION, see its --help).
#
# Exit codes: 0 merged (or queued) AND confirmed by reading the PR back.
# With --wait, 0 also when the PR merged at the head the call is bound to while
# the gate was being waited for.
# 1 the gate is shut and nothing was attempted, the pull request is a draft
# (reported at the first read that shows it, also with --wait), or its head
# conflicts with an entry of the merge queue (with --wait only once that entry
# has merged); with --wait also: the gate
# turned to a step that is not a waiting one (request-review once the checks
# have settled), --max-wait ran out while it still answered a request-review that
# was waited out (checks not settled, or a CodeRabbit wait under
# --request-coderabbit), the entry left the queue unmerged, or was outside the
# queue at the last read before --max-wait ran out.
# 75 only with --wait: --max-wait ran out, and the last read still answered a
# waiting step (wait, await-review, await-checks, await-capacity) or the entry
# was still in the queue. Nothing was refused. For an entry that is
# still in the queue, push nothing and run the same command again. Otherwise read
# the printed reason: when it names an action and its condition holds, do that
# first (await-checks: checks that never reported), else run the same command
# again. A conflict with an entry of the queue that lasts until --max-wait ends
# here too. Add --match-head and the head when the message names one: without it,
# a head pushed in between is accepted. It names none while GitHub still shows the
# head before a push.
# 2 an error — usage, lookup, the merge call itself failed, or it exited 0
# while nothing merged and nothing entered the queue; a merge that would close
# stacked pull requests (see --retarget-stacked); a green check carries a
# failure annotation (see --accept-step-failures; with --wait at the first read
# that shows it); with --match-head or --wait
# also: the head is not the one the call is bound to, or the PR merged at
# another head; with --wait also: the last
# read of the gate or of the PR failed when --max-wait ran out; with
# --request-coderabbit also: the comment read before posting the review
# request, or the post itself, failed (never retried; a failed read while
# waiting after a request is not an outcome). 1 is retryable
# later; 2 needs a human; 75 needs more time, or the action in its reason.

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH

set -uo pipefail

# --version answers "which copy am I running" without diffing installations.
# Two installations can declare the SAME number while shipping different
# scripts (netresearch/git-workflow-skill#209 measured exactly that, and the
# missing flag read as a missing feature for a dozen merges). So the resolved
# path is printed beside the version: the number says what the copy claims to
# be, the path says which file actually answered.
#
# The version is read from the SKILL.md NEXT TO the script, never from a
# checkout elsewhere -- a cached copy must report the number it was packaged
# with, or the answer is worse than none. \042 and \047 are the quote
# characters by octal code, so this awk program contains no quote of its own
# to terminate the single-quoted string it lives in.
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

REPO=""; PR=""; DRY=0; SELF_REVIEWED=0; RETARGET=0; WAIT=0; REQUEST_CR=0; ACCEPT_STEP_FAILURES=0
MATCH_HEAD=""; MATCH_SAYS="--match-head names"; STALE_FROM=""
WAIT_INTERVAL=20; WAIT_MAX=3600; WAIT_TUNED=0
# One read during --wait may take at most this long (the bound pr-status.sh
# puts on its own rate-limit lookup).
WAIT_READ_MAX=15
# Failed reads of the branch rules in a row; see gate_waitable.
RULES_MISSES=0; RULES_MISSES_MAX=5
# EX_TEMPFAIL of sysexits.h: the time is over, and nothing was refused.
EXIT_TIME_OVER=75
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() { printf 'pr-merge: %s\n' "$1" >&2; exit 2; }
need() { [ $# -ge 2 ] && [ -n "${2:-}" ] || die "$1 requires a value"; }

# Claude Code keeps replaced plugin versions beside the installed one and marks
# them with .orphaned_at. A session that still holds the path of such a copy
# would merge through a gate that lacks the checks added since, so a replaced
# copy hands the call to the newest version that is not marked. --version or
# --help as the first argument answers for the copy that was called.
run_installed_copy() {
  local root dir version own new="" script
  root="$(cd "$SCRIPT_DIR/../../.." 2>/dev/null && pwd)" || return 0
  [[ -f "$root/.orphaned_at" ]] || return 0
  own="$(basename "$root")"
  for dir in "$(dirname "$root")"/*/; do
    version="$(basename "$dir")"
    [[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ && ! -f "$dir/.orphaned_at" ]] || continue
    [[ -f "$dir/skills/git-workflow/scripts/pr-merge.sh" ]] || continue
    new="$(printf '%s\n' "$new" "$version" | sort -V | tail -1)"
  done
  [[ -n "$new" && "$new" != "$own" ]] || return 0
  [[ "$(printf '%s\n' "$own" "$new" | sort -V | tail -1)" == "$new" ]] || return 0
  script="$(dirname "$root")/$new/skills/git-workflow/scripts/pr-merge.sh"
  printf 'pr-merge: version %s was replaced; running the installed %s: %s\n' "$own" "$new" "$script" >&2
  exec bash "$script" "$@"
}
case "${1:-}" in
  --version|-h|--help) ;;
  *) run_installed_copy "$@" ;;
esac

while [ $# -gt 0 ]; do
  case "$1" in
    # An unset variable in the caller ("$N") must not mean "the current branch".
    "") die "empty argument; pass a pull request number, or, without -R, nothing for the pull request of the current branch" ;;
    -R|--repo) need "$@"; REPO="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --self-reviewed) SELF_REVIEWED=1; shift ;;
    --retarget-stacked) RETARGET=1; shift ;;
    --accept-step-failures) ACCEPT_STEP_FAILURES=1; shift ;;
    --match-head) need "$@"; MATCH_HEAD="$2"; shift 2 ;;
    --wait) WAIT=1; shift ;;
    --request-coderabbit) REQUEST_CR=1; shift ;;
    --interval) need "$@"; WAIT_INTERVAL="$2"; WAIT_TUNED=1; shift 2 ;;
    --max-wait) need "$@"; WAIT_MAX="$2"; WAIT_TUNED=1; shift 2 ;;
    --version) skill_version; exit 0 ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    -*) die "unknown flag: $1" ;;
    # owner/repo 123 without -R would otherwise drop the repository and act
    # on 123 of the current checkout.
    *)  [[ -z "$PR" ]] || die "one pull request only: got $(printf %q "$PR") and $(printf %q "$1"); a repository goes in -R"
        PR="$1"; shift ;;
  esac
done

if [ "$WAIT_TUNED" = "1" ] && [ "$WAIT" = "0" ]; then
  die "--interval and --max-wait only apply with --wait"
fi
for v in "$WAIT_INTERVAL" "$WAIT_MAX"; do
  # No leading zero: bash arithmetic reads 08 as an invalid octal number.
  [[ "$v" =~ ^(0|[1-9][0-9]*)$ ]] || die "--interval and --max-wait take whole seconds without a leading zero, got: $v"
done
[ "$WAIT_INTERVAL" -ge 1 ] || die "--interval must be at least 1"
[[ -z "$MATCH_HEAD" || "$MATCH_HEAD" =~ ^[0-9a-f]{40}$ ]] \
  || die "--match-head takes the full 40-character commit SHA, got: $(printf %q "$MATCH_HEAD")"
if [ "$REQUEST_CR" = "1" ] && [ "$WAIT" = "0" ]; then
  die "--request-coderabbit only applies with --wait"
fi
# Seconds after the reset CodeRabbit's notice names before the request is
# posted: the notice counts in whole minutes from its last edit, so a request
# sent on the second can still be refused. Settable for the tests.
CR_MARGIN="${PR_MERGE_CODERABBIT_MARGIN:-60}"
[[ "$CR_MARGIN" =~ ^(0|[1-9][0-9]*)$ ]] || CR_MARGIN=60
# Seconds after the end of the draft state in which a missing CodeRabbit result
# holds a merge (coderabbit_start_check). It covers the start of the review, not
# its length: a started review has a running check, and the gate waits for that.
# CodeRabbit first wrote 15 s after ready on
# lufox-digital/docker-development-skill#183, and 1 to 30 s after it on 82 pull
# requests of 2026-12-26; 120 is four times the longest. The full time is spent
# only where CodeRabbit never starts.
CR_START_MAX="${PR_MERGE_CODERABBIT_START_MAX:-120}"
[[ "$CR_START_MAX" =~ ^(0|[1-9][0-9]*)$ ]] || CR_START_MAX=120

# A GitLab merge request (host/group/project, #331) is read by pr-status.sh,
# but this script merges with gh only. Refuse before anything is called and
# name the command pr-status.sh prints for it, quoted with %q because the
# argument has not been checked yet. The other PR reference forms
# (owner/repo#N, a GitHub pull request URL) go to pr-status.sh as given, which
# resolves them and reports the repository and number this script then uses.
# The query and the fragment name nothing, so they are dropped first.
PR_URL="${PR%%[?#]*}"
if [[ "$PR_URL" =~ ^https?://github\.com/[^/]+/[^/]+/pull/[0-9]+(/.*)?$ ]]; then
  # The link names its host, and gh would merge owner/repo#N on GH_HOST, or on
  # the only host it is logged in to. Pinned here too, for the merge call.
  [[ "$(printf '%s' "${GH_HOST:-github.com}" | tr '[:upper:]' '[:lower:]')" == github.com ]] \
    || die "the URL names github.com, but GH_HOST is $(printf %q "$GH_HOST"); unset GH_HOST or pass the pull request of that host as owner/repo#N"
  export GH_HOST=github.com
  PR_URL=""
fi
case "$PR_URL" in
  http://*/-/merge_requests/*|https://*/-/merge_requests/*)
    die "$(printf %q "$PR") is a GitLab merge request; pr-merge.sh merges GitHub pull requests only. Read the gate with pr-status.sh $(printf %q "$PR") and run the cmd it prints on NEXT: merge" ;;
  *) ;;
esac
case "$REPO" in
  */*/*)
    case "${REPO%%/*}" in
      *.*) die "$(printf %q "$REPO") is a GitLab project; pr-merge.sh merges GitHub pull requests only. Read the gate with pr-status.sh -R $(printf %q "$REPO") $([[ -n "$PR" ]] && printf %q "$PR" || printf "<iid>") and run the cmd it prints on NEXT: merge" ;;
      *) ;;
    esac ;;
  *) ;;
esac

command -v gh >/dev/null || die "gh not found"
command -v jq >/dev/null || die "jq not found"
[ -x "$SCRIPT_DIR/pr-status.sh" ] || die "pr-status.sh not found next to this script"

# A warning, never a refusal: the commits that name an AI agent on a repository
# whose owner wants none (agent_attribution of pr-status.sh). Printed again only
# when a later read of --wait shows other commits.
ATTRIBUTION_SAID=""
attribution_warn() {
  local text
  text=$(jq -r '(.agent_attribution // []) as $a | select(($a | length) > 0)
    | "pr-merge: WARNING: \($a | length) commit(s) of \(.repo)#\(.number) name an AI agent, and \(.repo | split("/")[0]) wants none; after the merge they stay in the history:",
      ($a[] | "    \(.oid[0:8]) \(.headline) — \(.marks | join(", "))")' <<<"$STATUS" 2>/dev/null) || return 0
  [[ -n "$text" && "$text" != "$ATTRIBUTION_SAID" ]] || return 0
  ATTRIBUTION_SAID=$text
  printf '%s\n' "$text" >&2
}

# A call without a number merges what the current branch stands for, so the
# commit the caller has checked out must be the one that is merged. Branch and
# commit are read once, at the start: work in the checkout may go on while
# --wait waits. The pull request is compared after every read, because it can
# get a new head meanwhile.
UNNAMED=0; LOCAL_HEAD=""; LOCAL_BRANCH=""
if [[ -z "$PR" ]]; then
  UNNAMED=1
  LOCAL_HEAD=$(git rev-parse --verify -q HEAD 2>/dev/null) || LOCAL_HEAD=""
  LOCAL_BRANCH=$(git branch --show-current 2>/dev/null) || LOCAL_BRANCH=""
fi
unnamed_check() {
  local want
  [[ "$UNNAMED" == "1" ]] || return 0
  # Nothing is left to merge, and the gate says so itself.
  [[ "$PRSTATE" != "MERGED" && "$PRSTATE" != "CLOSED" ]] || return 0
  # With push.default=upstream gh takes the branch this one tracks, so a new
  # branch on top of a release branch would stand for the release pull request.
  [[ "$HEADREF" == "$LOCAL_BRANCH" ]] \
    || die "not merging $REPO#$PR: no pull request was named, and its branch $HEADREF is not the local branch ${LOCAL_BRANCH:-(none)}. Name it if you mean it: pr-merge.sh -R $REPO $PR"
  # Pushed, but GitHub still shows the old head: the gate answers wait for it,
  # and the next read compares again. Not in the merge queue: the wait there
  # reads no head, and what the queue merges is the old one.
  if [[ "$INQUEUE" != "true" && "$(jq -r '.next.stale_head // false' <<<"$STATUS")" == "true" ]]; then
    return 0
  fi
  want=$(jq -r '.headOid // ""' <<<"$STATUS")
  # The same state, read without stale_head (a failed git ls-remote).
  if [[ "$INQUEUE" != "true" && -n "$STALE_FROM" && "$want" == "$STALE_FROM" ]]; then
    return 0
  fi
  [[ -n "$want" && "$want" == "$LOCAL_HEAD" ]] \
    || die "not merging $REPO#$PR: no pull request was named, and the local HEAD ${LOCAL_HEAD:0:8} at the start of this call is not its head commit ${want:0:8}. Push or pull if needed and run this again, or name it: pr-merge.sh -R $REPO $PR"
}

# --match-head: compared on every read, so nothing is posted (--self-reviewed,
# --request-coderabbit) or waited for on another head, and a pull request that
# somebody merged at another head is not reported as merged. 2, not 1: waiting
# does not bring the old head back. The one exception is STALE_FROM (see
# bind_wait_head), which is waited on.
match_head_check() {
  local now
  [[ -n "$MATCH_HEAD" ]] || return 0
  now=$(jq -r '.headOid // ""' <<<"$STATUS")
  [[ "$now" != "$MATCH_HEAD" ]] || return 0
  # GitHub still shows the head before the push that --wait is bound to. Every
  # answer of the gate is about the replaced commit then: wait, post nothing.
  if [[ -n "$STALE_FROM" && "$now" == "$STALE_FROM" && "$PRSTATE" == "OPEN" ]]; then
    ACTION="wait"
    WHY="GitHub still shows ${now:0:8}, the head before the push of ${MATCH_HEAD:0:8}. If it stays there and no workflow run exists for ${MATCH_HEAD:0:8}, the push event was lost: re-stamp the commit and push again"
    return 0
  fi
  die "not merging $REPO#$PR: $MATCH_SAYS $MATCH_HEAD, but the head is ${now:-unknown} (state $PRSTATE). Review that head first."
}

# --wait without --match-head: the head of the first read is the one the caller
# decided to merge, so it is named from then on as if by --match-head. A push
# during the wait would otherwise be merged unreviewed as soon as the gate opens
# for it. Right after a push GitHub can still show the old head (stale_head of
# pr-status.sh). The call is for the pushed head then, so that one is named, and
# STALE_FROM keeps the old one as a head to wait on, never to merge.
bind_wait_head() {
  [[ "$WAIT" == "1" && "$DRY" != "1" && -z "$MATCH_HEAD" ]] || return 0
  MATCH_SAYS="--wait started on"
  MATCH_HEAD=$(jq -r '.headOid // ""' <<<"$STATUS")
  if [[ "$(jq -r '.next.stale_head // false' <<<"$STATUS")" == "true" ]]; then
    STALE_FROM=$MATCH_HEAD
    MATCH_HEAD=$(jq -r '.next.pushed_head // .headOid // ""' <<<"$STATUS")
  fi
}

# CodeRabbit skips drafts and starts when the draft state ends. Until its first
# write no review is in flight and the gate answers merge; #183 (see
# CR_START_MAX) was queued 14 s after ready and merged with three findings open.
# --wait turns that merge into a wait; without it the merge goes on with a note.
CR_SINCE=""; CR_SINCE_AT=0; CR_HOLD_LEFT=""
coderabbit_start_check() {
  local since age
  CR_HOLD_LEFT=""
  [[ "$ACTION" == "merge" ]] || return 0
  since=$(jq -r '.coderabbit_due_since // ""' <<<"$STATUS")
  age=$(jq -rn --arg t "$since" 'now - ($t | fromdateiso8601) | floor' 2>/dev/null) || return 0
  # The draft state ended before the first read that shows its end, so the age
  # is at least the time since that read: a local clock behind GitHub's cannot
  # stretch the wait. The draft state can end while this call runs, so the run
  # time of the call says nothing about it.
  [[ "$since" == "$CR_SINCE" ]] || { CR_SINCE="$since"; CR_SINCE_AT=$SECONDS; }
  [[ "$age" -ge $((SECONDS - CR_SINCE_AT)) ]] || age=$((SECONDS - CR_SINCE_AT))
  [[ "$age" -lt "$CR_START_MAX" ]] || return 0
  if [[ "$WAIT" == "1" && "$DRY" != "1" ]]; then
    ACTION="wait"
    CR_HOLD_LEFT=$((CR_START_MAX - age))
    WHY="marked ready at $since and CodeRabbit has no result for this head yet; holding the merge for it until ${CR_START_MAX}s after that time"
  else
    printf 'pr-merge: note: %s#%s was marked ready at %s and CodeRabbit has no result for this head yet, so its findings can come after the merge; --wait holds the merge for it\n' \
      "$REPO" "$PR" "$since" >&2
  fi
}

# A pull request also reads as CLEAN against its base while it conflicts with one
# that is already in the merge queue. The queue then removes the later entry with
# the reason merge_conflict, once after 27 minutes in the queue. So its head is
# merged with the head of each entry first, by git merge-tree, which touches no
# working tree and no branch. A conflict turns merge into a wait. A check that
# cannot run stops nothing: one line on stderr says what was not checked.
#
# The commits come from the clone in the current directory when it has them,
# otherwise from one fetch into a temporary repository, without file contents
# (git reads the few that a merge needs later). A shallow clone is not used: its
# merge base can be missing or wrong.
#
# Not covered: a pull request that enters the queue between this read and the
# enqueue, as when two calls run at the same time; a conflict that only a
# combination of entries causes; and code that merges without a conflict but
# fails its tests.
QC_DIR=""; QC_HELD=""; QC_NAMES=""; QC_WHY=""; QC_SAID=""; QC_END=0
# Seconds for the git calls of one check. Settable for the tests.
QC_MAX="${PR_MERGE_QUEUE_CHECK_MAX:-60}"
[[ "$QC_MAX" =~ ^[1-9][0-9]*$ ]] || QC_MAX=60
trap 'rm -rf "$QC_DIR"' EXIT
# timeout(1) runs git in a process group of its own, which Ctrl-C does not
# reach. Without this trap the script would go on to the merge.
trap 'exit 130' INT

queue_note() { # queue_note <with what>
  local what="$1"
  [[ "$what" != "$QC_SAID" ]] || return 0
  QC_SAID=$what
  printf 'pr-merge: note: %s#%s was not checked for a conflict with %s\n' "$REPO" "$PR" "$what" >&2
}

# git within what is left of QC_MAX. Without timeout(1) git may not use the
# network, because a call that hangs would hold the merge.
queue_git() {
  local left=$((QC_END - SECONDS))
  [[ "$left" -ge 1 ]] || return 124
  if command -v timeout >/dev/null 2>&1; then
    GIT_TERMINAL_PROMPT=0 timeout "$left" git "$@" </dev/null 2>/dev/null
  else
    GIT_TERMINAL_PROMPT=0 GIT_NO_LAZY_FETCH=1 git "$@" </dev/null 2>/dev/null
  fi
}

queue_fetch() { # queue_fetch <sha>...
  local repo="$QC_DIR/repo.git"
  command -v timeout >/dev/null 2>&1 || return 1
  if [[ ! -d "$repo" ]]; then
    queue_git init -q --bare "$repo" \
      && queue_git --git-dir="$repo" config remote.origin.url "https://${GH_HOST:-github.com}/$REPO.git" \
      && queue_git --git-dir="$repo" config credential.helper '' \
      && queue_git --git-dir="$repo" config --add credential.helper '!gh auth git-credential' \
      && queue_git --git-dir="$repo" config gc.auto 0 \
      && queue_git --git-dir="$repo" config maintenance.auto false \
      || return 1
  fi
  queue_git --git-dir="$repo" fetch -q --no-tags --filter=blob:none origin "$@"
}

# queue_pair <head> <other head> <git option>: merge the two and keep the answer
# in $QC_DIR/<head>-<other head>: empty for a clean merge, else the files. Fails
# when git gives no answer. The exit status decides, not the list: a conflict can
# name no file.
queue_pair() {
  local head="$1" other="$2" where="$3" file out rc=0
  file="$QC_DIR/$head-$other"
  GIT_NO_LAZY_FETCH=1 queue_git "$where" cat-file -e "$head^{commit}" \
    && GIT_NO_LAZY_FETCH=1 queue_git "$where" cat-file -e "$other^{commit}" || return 1
  out=$(queue_git "$where" merge-tree --write-tree --name-only --no-messages "$head" "$other") || rc=$?
  [[ "$rc" -le 1 && "${out%%$'\n'*}" =~ ^[0-9a-f]{40,64}$ ]] || return 1
  if [[ "$rc" == "0" ]]; then
    : > "$file"
  elif [[ "$out" == *$'\n'* ]]; then
    printf '%s\n' "${out#*$'\n'}" > "$file"
  else
    echo "git names no file" > "$file"
  fi
}

# The entries of the queue of the base branch, and what became of the pull
# requests in QC_HELD, the ones with a conflict. The list alone does not say it:
# it can read empty for a moment while an entry is still queued, and a pull
# request that the queue has merged can read as open for some minutes.
queue_read() {
  local bound=() num held=""
  for num in $QC_HELD; do
    held="$held h$num: pullRequest(number:$num){ state isInMergeQueue
      timelineItems(last:1, itemTypes:[REMOVED_FROM_MERGE_QUEUE_EVENT]){ nodes{ ... on RemovedFromMergeQueueEvent{ reason } } } }"
  done
  if command -v timeout >/dev/null 2>&1; then bound=(timeout "$WAIT_READ_MAX"); fi
  # shellcheck disable=SC2016  # GraphQL variables, not shell
  ${bound[@]+"${bound[@]}"} gh api graphql -f owner="${REPO%%/*}" -f name="${REPO##*/}" -f base="$BASEREF" -f query='
  query($owner:String!,$name:String!,$base:String!){
    repository(owner:$owner,name:$name){
      mergeQueue(branch:$base){ entries(first:100){ totalCount nodes{ pullRequest{ number headRefOid } } } }
      '"$held"'
    }
  }' 2>/dev/null
}

queue_hold() {
  ACTION="wait"
  WHY=$QC_WHY
}

queue_conflict_check() {
  local head q rows merged queued total num oid file files seen=0 unknown="" missing=()
  [[ "$ACTION" == "merge" && "$QUEUE" == "true" && "$INQUEUE" != "true" ]] || return 0
  head=$(jq -r '.headOid // ""' <<<"$STATUS")
  if ! [[ "$head" =~ ^[0-9a-f]{40}$ && -n "$BASEREF" ]]; then
    queue_note "the merge queue: pr-status.sh named no head commit or no base branch"
    return 0
  fi
  if ! q=$(queue_read) || ! rows=$(jq -er '.data.repository
      | [ to_entries[] | select(.key | test("^h[0-9]+$")) | .value + {num: .key[1:]} ] as $held
      | [ .mergeQueue.entries.nodes[] | .pullRequest.number | tostring ] as $listed
      | [ ([ $held[] | select(.state == "MERGED" or .timelineItems.nodes[0].reason == "merged") | .num ][0] // "-"),
          ([ $held[] | select(.isInMergeQueue and (.num | IN($listed[]) | not)) | .num ][0] // "-"),
          (.mergeQueue.entries.totalCount | tostring) ],
        (.mergeQueue.entries.nodes[] | .pullRequest | select(. != null) | [ (.number | tostring), .headRefOid ])
      | @tsv' <<<"$q" 2>/dev/null); then
    # The conflict that was found stays one, so a failed read does not end the wait.
    if [[ -n "$QC_HELD" ]]; then queue_hold; return 0; fi
    queue_note "the merge queue: its entries could not be read"
    return 0
  fi
  IFS=$'\t' read -r merged queued total <<<"$rows"
  rows=$(tail -n +2 <<<"$rows")
  if [[ "$merged" != "-" ]]; then
    ACTION="rebase"
    WHY="conflicts with #$merged, which has merged. Rebase onto $BASEREF and resolve the conflict. The conflicts that were found: $QC_NAMES"
    return 0
  fi
  # Still queued, but missing from the list.
  if [[ "$queued" != "-" ]]; then queue_hold; return 0; fi
  if [[ -n "$rows" && -z "$QC_DIR" ]] && ! QC_DIR=$(mktemp -d); then
    QC_DIR=""
    queue_note "the merge queue: no temporary directory"
    return 0
  fi

  QC_END=$((SECONDS + QC_MAX))
  while IFS=$'\t' read -r num oid; do
    [[ -n "$num" ]] || continue
    seen=$((seen + 1))
    [[ "$num" != "$PR" && ! -f "$QC_DIR/$head-$oid" ]] || continue
    if [[ "$(queue_git rev-parse --is-shallow-repository)" != "false" ]] || ! queue_pair "$head" "$oid" --no-pager; then
      missing+=("$oid")
    fi
  done <<<"$rows"
  if [[ "${#missing[@]}" -gt 0 ]]; then
    # One head that cannot be fetched fails the whole fetch, so then each one is
    # fetched alone.
    queue_fetch "$head" "${missing[@]}" \
      || for oid in "${missing[@]}"; do queue_fetch "$head" "$oid"; done
    for oid in "${missing[@]}"; do queue_pair "$head" "$oid" --git-dir="$QC_DIR/repo.git"; done
  fi

  QC_HELD=""; QC_NAMES=""
  while IFS=$'\t' read -r num oid; do
    [[ -n "$num" && "$num" != "$PR" ]] || continue
    file="$QC_DIR/$head-$oid"
    if [[ ! -f "$file" ]]; then
      unknown="$unknown #$num"
    elif [[ -s "$file" ]]; then
      files=$(awk 'NR <= 10 { s = s (NR > 1 ? ", " : "") $0 } END { print s (NR > 10 ? " and " NR - 10 " more" : "") }' "$file")
      QC_NAMES="$QC_NAMES${QC_NAMES:+; }#$num ($files)"
      QC_HELD="$QC_HELD $num"
    fi
  done <<<"$rows"
  [[ "$total" -le "$seen" ]] || unknown="$unknown${unknown:+ and} $((total - seen)) more entries"
  [[ -z "$unknown" ]] || queue_note "${unknown# } in the merge queue"
  [[ -n "$QC_HELD" ]] || return 0
  QC_WHY="conflicts with a pull request in the merge queue: $QC_NAMES. The queue would remove $REPO#$PR when the other one merges. After that merge, rebase onto $BASEREF and resolve the conflict. If the other one leaves the queue unmerged, this one can be queued; --wait does that"
  queue_hold
}

# With "soft" (the re-reads of --wait), a failed read returns 1 and leaves
# every variable as the previous read set it: one failed read is not a gate
# state. Without it, a failed read ends the script with exit 2.
read_status() {
  local soft="${1:-}" st fields a w r p q iq ps m c h b
  if ! st=$("$SCRIPT_DIR/pr-status.sh" ${REPO:+-R "$REPO"} ${PR:+"$PR"} --json); then
    [ "$soft" = "soft" ] && return 1
    die "pr-status.sh failed"
  fi

  # Tab-separated, read with a tab-only IFS: the default IFS splits on spaces
  # too, which would tear `why` apart. A tab is still IFS whitespace, so an
  # empty field collapses and every later variable shifts by one — which is
  # why the fields that can be empty come last. `jq -e` turns a schema change
  # or truncated output into a failure here rather than an empty ACTION
  # further down.
  if ! fields=$(printf '%s' "$st" | jq -er '
    [ .next.action,
      (.next.why // "-"),
      .repo,
      (.number|tostring),
      (.queue_active|tostring),
      (.queue_entry != null | tostring),
      (.state // "-"),
      (.merge_methods|join(",")),
      (.cross_repository|tostring),
      ((.draft // false)|tostring),
      (.head // ""),
      (.base // "")
    ] | @tsv'); then
    [ "$soft" = "soft" ] && return 1
    die "pr-status.sh returned unexpected JSON"
  fi

  IFS=$'\t' read -r a w r p q iq ps m c d h b <<EOF
$fields
EOF
  if [ -z "$a" ] || [ -z "$r" ] || [ -z "$p" ]; then
    [ "$soft" = "soft" ] && return 1
    die "pr-status.sh returned no action"
  fi
  STATUS=$st; ACTION=$a; WHY=$w; REPO=$r; PR=$p; QUEUE=$q; INQUEUE=$iq
  PRSTATE=$ps; METHODS=$m; CROSS=$c; DRAFT=$d; HEADREF=$h; BASEREF=$b
  if [[ "$ACTION" = "rules-unavailable" ]]; then RULES_MISSES=$((RULES_MISSES + 1)); else RULES_MISSES=0; fi
  attribution_warn
  unnamed_check
  bind_wait_head
  match_head_check
  coderabbit_start_check
  queue_conflict_check
}

# A draft is never merged, whatever its checks do. pr-status.sh answers wait for
# a draft while a check runs, so that --watch stays quiet (#228); --wait used to
# take that wait at its word and sat out every check before it reported the draft
# (lufox-digital/retro-skill#331 and lufox-digital/typo3-docs-skill#213 on
# 2026-12-12). Stop at the first read that shows a draft, before anything is
# posted.
draft_stop() {
  [[ "$DRAFT" = "true" ]] || return 0
  if [[ "$REQUEST_CR" = "1" ]]; then
    printf 'pr-merge: --request-coderabbit: %s#%s is a draft, and this call posts no @coderabbitai review on a draft.\n' \
      "$REPO" "$PR" >&2
  fi
  printf 'pr-merge: not merging %s#%s — it is a draft. Mark it ready (gh pr ready %s --repo %s) and run this again.\n' \
    "$REPO" "$PR" "$PR" "$REPO" >&2
  exit 1
}

# A merge in a copy that another forge pushes to gives its branch a commit the
# source does not have, and the push mirror stops there.
mirror_stop() {
  local text
  text=$(jq -r '(.repo_description // "") | gsub("[[:cntrl:]]"; " ")' <<<"$STATUS")
  [[ "$text" =~ (^|[^[:alnum:]])[Mm]irror\ of\  ]] || return 0
  printf 'pr-merge: not merging %s#%s — the repository is a mirror; make the change in its source. Its description: %s\n' \
    "$REPO" "$PR" "$text" >&2
  exit 1
}

# A step under continue-on-error that fails leaves its check green, and only a
# failure annotation on the run says so. agent-system-evals#132 nearly merged
# without the version bump its advisory check had asked for. --wait calls this at
# every read too: SonarCloud annotates some of its open issues with the level
# failure, often long before the last test job ends.
step_failures_stop() {
  local failures
  [[ "$ACCEPT_STEP_FAILURES" != "1" ]] || return 0
  # Right after a push GitHub can still show the old head (see bind_wait_head).
  # Its annotations say nothing about the pushed one.
  if [[ -n "$STALE_FROM" ]] && jq -e --arg old "$STALE_FROM" '.headOid == $old' <<<"$STATUS" >/dev/null; then
    return 0
  fi
  failures=$(jq -r '(.checks.passed_with_failure // [])[] | "    \(.name): \(.message)\(if .url then " (\(.url))" else "" end)"' <<<"$STATUS") \
    || die "pr-status.sh returned unexpected JSON"
  [[ -n "$failures" ]] || return 0
  {
    printf 'pr-merge: not merging %s#%s — these checks passed, but their run carries a failure annotation (for example a step under continue-on-error that failed):\n' "$REPO" "$PR"
    printf '%s\n' "$failures"
    printf '  Read each run. If the failures are accepted, run this script again with --accept-step-failures.\n'
  } >&2
  # 2: waiting does not change a finished run.
  exit 2
}

read_status
if [[ "$UNNAMED" == "1" ]]; then
  # pr-status.sh accepts such a call only on GH_HOST, or on github.com without
  # it; the gh calls here must go to the same host.
  export GH_HOST="${GH_HOST:-github.com}"
  printf 'pr-merge: no pull request named; the current branch resolves to %s#%s: %s\n' \
    "$REPO" "$PR" "$(jq -r '(.title // "") | gsub("[[:cntrl:]]"; " ")' <<<"$STATUS")" >&2
fi
draft_stop
mirror_stop

# --self-reviewed clears a review demand that the author may satisfy in person.
# Two refusals qualify: `review-required`, where the policy wants a review and
# does not care whose, and `bot-review-unsatisfiable`, where the demanded bot
# review cannot arrive at all. Both are demands for A review; neither is a
# host gate. A pending bot request is not on the list, because requesting a
# reviewer commits you to waiting for its answer, and pr-status.sh keeps the
# attestation inert while one is in flight.
#
# The flag does not open the gate directly — it posts the on-the-record
# `Self-review: <head-sha>` attestation comment pr-status.sh reads back, then
# asks again. Everything else about the gate stays exactly as strict: any
# other refusal, a non-author caller, or a live review path leaves the flag
# without effect.
# The head the call started on: the head the operator saw when they decided to
# attest. A Self-review attestation is posted for this head only, on the first
# read or mid-wait (see the --wait loop below).
START_HEAD=$(printf '%s' "$STATUS" | jq -r '.headOid // ""')

# self_review_attest: post the attestation for the head of the last read and
# read the gate again. Refuses (exit 2) a reason, author or caller the flag
# does not cover.
self_review_attest() {
  SR_FIELDS=$(printf '%s' "$STATUS" | jq -er '
    [ (.next.reason // "-"),
      ((.self_review_on_head // false)|tostring),
      (.headOid // ""), (.author // ""),
      ((.author_is_bot // false)|tostring),
      (.reviewDecision // "" | if . == "" then "-" else . end)
    ] | @tsv') || die "pr-status.sh returned unexpected JSON"
  IFS=$'\t' read -r SR_REASON SR_HAVE SR_HEAD SR_AUTHOR SR_AUTHOR_BOT SR_DECISION <<EOF
$SR_FIELDS
EOF
  # Keyed on the reason the REFUSING BRANCH stamped, never re-derived from the
  # account-global quota state: a request-review can also come from e.g. the
  # classic require_last_push_approval gate — a satisfiable human approval —
  # and with the monthly quota marker set on this machine a global test would
  # post a factually false "unsatisfiable" attestation into permanent PR
  # history there.
  case "$SR_REASON" in
    review-required|bot-review-unsatisfiable) ;;
    *)
      die "--self-reviewed refused: this request-review is not one the author may satisfy in person (reason: $SR_REASON) — a live review path exists, use it" ;;
  esac
  # pr-status.sh keeps the attestation inert under these two review decisions
  # (see $self_attested), while its request-review still carries a reason
  # accepted above. Posting would leave a permanent comment the gate ignores
  # (#530). Not a refusal: under --wait the approval can still arrive (a
  # workflow that approves after the checks pass), and the wait goes on.
  case "$SR_DECISION" in
    REVIEW_REQUIRED)
      printf 'pr-merge: --self-reviewed posted no attestation: a host approval is missing on %s#%s (reviewDecision REVIEW_REQUIRED), and the gate ignores the attestation until someone other than the author approves the head\n' "$REPO" "$PR" >&2
      return 0 ;;
    CHANGES_REQUESTED)
      printf 'pr-merge: --self-reviewed posted no attestation: changes were requested on %s#%s (reviewDecision CHANGES_REQUESTED), and the gate ignores the attestation until that review is answered\n' "$REPO" "$PR" >&2
      return 0 ;;
    *)
      # Any other decision (APPROVED, none): the checks below decide.
      ;;
  esac
  # A bot-authored pull request can never satisfy the author check below, so
  # the generic refusal would send the operator looking for a way to become
  # renovate. Named separately, with the path that does exist: approving the
  # head as yourself satisfies the same gate, and pr-merge then merges without
  # any flag (#280). No relaxation — a third party still cannot mint an
  # attestation for someone else's pull request.
  if [ "$SR_AUTHOR_BOT" = "true" ]; then
    die "--self-reviewed refused: $SR_AUTHOR is a bot, and the attestation is an assertion by the PR author — a bot never reads the diff, so this flag has no meaning here. Review the diff and approve it as yourself: gh pr review $PR --repo $REPO --approve, then re-run this script without --self-reviewed."
  fi
  VIEWER=$(gh api user --jq .login 2>/dev/null) || die "--self-reviewed: could not resolve the authenticated gh user"
  if [ "$VIEWER" != "$SR_AUTHOR" ]; then
    die "--self-reviewed refused: the attestation must come from the PR author ($SR_AUTHOR); gh is authenticated as $VIEWER"
  fi
  if [ "$SR_HAVE" != "true" ]; then
    # The comment is permanent, so a merge that will be refused gets none. With
    # --wait a conflict with a queue entry is no refusal: it can end.
    step_failures_stop
    if [[ "$WAIT" != "1" || "$DRY" == "1" ]]; then
      ACTION="merge"
      queue_conflict_check
      if [[ "$ACTION" != "merge" ]]; then
        printf 'pr-merge: not merging %s#%s — %s: %s\n' "$REPO" "$PR" "$ACTION" "$WHY" >&2
        exit 1
      fi
    fi
    # The body states which of the two demands is being satisfied. Writing
    # "unsatisfiable" where the truth is "a review was required and I wrote it"
    # puts a false claim about a bot into permanent pull-request history.
    if [ "$SR_REASON" = "bot-review-unsatisfiable" ]; then
      WHY_TEXT='The bot review this pull request demands is unsatisfiable (Copilot quota wall or repeated bot failures on this head).'
    else
      WHY_TEXT='This pull request requires a review and no bot review is in flight; a review by the author satisfies that requirement.'
    fi
    BODY=$(printf 'Self-review: %s\n\n%s The diff on this head was reviewed by the PR author; this comment is the on-the-record attestation the merge gate reads back. It stops matching on the next push.' "$SR_HEAD" "$WHY_TEXT")
    if [ "$DRY" = "1" ]; then
      # A dry run must not flip persistent gate state: the attestation comment
      # IS the gate-opening write, so it is previewed, never posted.
      printf 'pr-merge: dry-run — would post the Self-review attestation for %s on %s#%s, re-read the gate and merge\n' "${SR_HEAD:0:12}" "$REPO" "$PR"
      exit 0
    fi
    gh pr comment "$PR" --repo "$REPO" --body "$BODY" >/dev/null \
      || die "--self-reviewed: posting the attestation comment failed"
    printf 'pr-merge: posted Self-review attestation for %s on %s#%s\n' "${SR_HEAD:0:12}" "$REPO" "$PR" >&2
  fi
  read_status
  draft_stop
}

if [ "$SELF_REVIEWED" = "1" ] && [ "$ACTION" = "request-review" ]; then
  self_review_attest
fi

OWNER="${REPO%%/*}"; NAME="${REPO##*/}"

outcome() {
  # --wait passes a bound in seconds: a read that hangs then ends as a failed
  # read instead of holding the wait past --max-wait. Without timeout(1) (e.g.
  # stock macOS) the read stays unbounded.
  local bound=()
  if [ -n "${1:-}" ] && command -v timeout >/dev/null 2>&1; then
    bound=(timeout "$1")
  fi
  # shellcheck disable=SC2016  # $owner/$name/$pr are GraphQL variables, not shell
  ${bound[@]+"${bound[@]}"} gh api graphql -f owner="$OWNER" -f name="$NAME" -F pr="$PR" -f query='
  query($owner:String!,$name:String!,$pr:Int!){
    repository(owner:$owner,name:$name){
      pullRequest(number:$pr){
        state headRefOid isInMergeQueue autoMergeRequest{ enabledBy{ login } }
      }
    }
  }' 2>/dev/null
}

# --match-head on a pull request that an outcome read reports as merged: another
# commit can have been pushed and merged since the last gate read, and that is no
# success for this caller.
merged_head_check() { # merged_head_check <outcome JSON>
  local json="$1" now
  [[ -n "$MATCH_HEAD" ]] || return 0
  now=$(jq -r '.data.repository.pullRequest.headRefOid // ""' <<<"$json" 2>/dev/null)
  [[ "$now" == "$MATCH_HEAD" ]] \
    || die "$REPO#$PR reads as merged, but at head ${now:-unknown}, while $MATCH_SAYS $MATCH_HEAD. Nobody checked the merged head here: review it."
}

# --wait spends one budget across both waits below — for the gate to open and
# for a queue entry to merge — so --max-wait bounds the whole call. Two bounds:
# the sum of the sleeps, which a test can drive, and the wall clock, which also
# counts the time each read takes. The clock starts with the first wait, so a
# call that never waits behaves as it did before.
WAITED=0; DEADLINE=""
start_wait() {
  [[ -z "$DEADLINE" ]] || return 0
  DEADLINE=$((SECONDS + WAIT_MAX))
  many_waits_note
}
# Several waits side by side each end at their own --max-wait. The count takes
# the calls with the same grandparent as this one. For an agent that starts each
# call in its own shell, that is the agent, so another agent session does not
# count. A subshell of a call has another grandparent. The count is a hint only:
# windows of one tmux server and detached calls can count each other, and a call
# behind timeout(1) or inside a further subshell can be missed. There is no line
# when ps or awk is missing or when ps does not list the parent of this call.
many_waits_note() {
  local others
  others=$(ps -ww -u "$(id -u)" -o pid=,ppid=,args= 2>/dev/null | awk -v me="$$" '
    { up[$1] = $2 }
    $4 ~ /(^|\/)pr-merge\.sh$/ && / --wait( |$)/ { call[$1] = 1 }
    END { if (up[me] in up) for (p in call) if (p != me && up[up[p]] == up[up[me]]) n++; print n + 0 }' 2>/dev/null) || return 0
  [[ "$others" -gt 0 ]] || return 0
  printf 'pr-merge: note: %s other pr-merge.sh --wait call(s) run beside this one; pr-sweep.sh drives a list of pull requests in one process (it passes on no options such as --self-reviewed or --request-coderabbit)\n' "$others" >&2
}
# time_over_note: the last lines of an exit 75. A new call binds to the head of its
# own first read, so the head that this call was bound to is named. Not while GitHub
# still shows the head before a push: --match-head refuses that one, and without it
# the new call waits for the pushed head again.
time_over_note() { # time_over_note [queued]
  local head="$MATCH_HEAD" cmd advice
  if [[ -n "$STALE_FROM" ]] && jq -e --arg old "$STALE_FROM" '.headOid == $old' <<<"$STATUS" >/dev/null 2>&1; then head=""; fi
  # Only await-checks: the commands of the other waiting steps (withdraw the request
  # to a team, amend and push again) hold under a condition that the reason names.
  cmd=""
  if [[ "$ACTION" == "await-checks" ]]; then
    cmd=$(jq -r '.next | select(.action == "await-checks") | .cmd // empty' <<<"$STATUS" 2>/dev/null) || cmd=""
  fi
  [[ -z "$cmd" ]] || printf '  action: %s\n' "$cmd" >&2
  advice="when an action is named and its condition holds, do that first; else run the same command again"
  # The gate of a queued entry can name rebase or fix-ci, and the push would drop the entry.
  [[ "${1:-}" != "queued" ]] || advice="push nothing, because a push removes the entry from the queue; run the same command again"
  printf '  time over, not a refusal: %s%s\n' "$advice" "${head:+ with --match-head $head}" >&2
}
# The next sleep: what is left of --max-wait and of the wall-clock deadline,
# at most --interval, and at most what is left of a hold for the start of
# CodeRabbit. Once one of the first two is used up it is 0 or less, which ends
# the wait.
next_step() {
  local step=$WAIT_INTERVAL
  [ -n "$CR_HOLD_LEFT" ] && [ "$CR_HOLD_LEFT" -lt "$step" ] && step=$CR_HOLD_LEFT
  [ $((WAIT_MAX - WAITED)) -lt "$step" ] && step=$((WAIT_MAX - WAITED))
  [ $((DEADLINE - SECONDS)) -lt "$step" ] && step=$((DEADLINE - SECONDS))
  printf '%s\n' "$step"
}

# The steps pr-status.sh answers while something is still on its way: checks
# running, a requested bot review not delivered yet, a queue entry, a runner
# shortage. The same list pr-sweep.sh keeps waiting on.
is_waiting() {
  case "$1" in
    wait|await-review|await-checks|await-capacity) return 0 ;;
    *) return 1 ;;
  esac
}

# drop_report: why the queue removed the entry, and which checks failed there.
# The pull request shows neither: the queue runs its checks on a commit of its
# own, and the gate answers "merge — clean" for an entry that has just failed.
drop_report() {
  local q reason at sha runs statuses failed bound=()
  # As in outcome(): a read that hangs must not hold the caller past --max-wait.
  if command -v timeout >/dev/null 2>&1; then bound=(timeout "$WAIT_READ_MAX"); fi
  # shellcheck disable=SC2016  # GraphQL variables, not shell
  q=$(${bound[@]+"${bound[@]}"} gh api graphql -f owner="$OWNER" -f name="$NAME" -F pr="$PR" -f query='
  query($owner:String!,$name:String!,$pr:Int!){
    repository(owner:$owner,name:$name){
      pullRequest(number:$pr){
        timelineItems(last:1, itemTypes:[REMOVED_FROM_MERGE_QUEUE_EVENT]){ nodes{
          ... on RemovedFromMergeQueueEvent{ createdAt reason beforeCommit{ oid } } } }
      }
    }
  }' 2>/dev/null) || q=""
  IFS=$'\t' read -r reason at sha < <(jq -r '.data.repository.pullRequest.timelineItems.nodes[0] // empty
    | [ .reason // "none given", .createdAt // "-", .beforeCommit.oid // "-" ] | @tsv' <<<"$q" 2>/dev/null)
  if [[ -z "${reason:-}" ]]; then
    echo "  reason: not readable; see references/merge-gate-watcher.md, \"A queued PR can silently leave the merge queue\""
    return 0
  fi
  printf '  reason: %s (%s)\n' "$reason" "$at"
  if [[ "$reason" = "merged" ]]; then
    echo "  The queue merged it; GitHub can show it as open for some minutes. Read its state again before you do anything."
    return 0
  fi
  [[ "$sha" != "-" ]] || return 0
  # A required check reports as a check run or as a commit status.
  if ! runs=$(${bound[@]+"${bound[@]}"} gh api "repos/$REPO/commits/$sha/check-runs?per_page=100" --paginate 2>/dev/null \
      | jq -r '.check_runs[]? | select(.conclusion | IN("failure", "timed_out", "startup_failure"))
          | "  failed in the queue: \(.name) — \(.details_url)"') \
    || ! statuses=$(${bound[@]+"${bound[@]}"} gh api "repos/$REPO/commits/$sha/status?per_page=100" --paginate 2>/dev/null \
      | jq -r '.statuses[]? | select(.state | IN("failure", "error"))
          | "  failed in the queue: \(.context) — \(.target_url // "no link")"'); then
    echo "  failed checks: not readable; see https://github.com/$REPO/commit/$sha/checks"
    return 0
  fi
  failed="$runs${runs:+${statuses:+$'\n'}}$statuses"
  [[ -n "$failed" ]] || return 0
  printf '%s\n  Read the log of a failed check before you queue the pull request again, also when the check passed on the pull request.\n' "$failed"
}

# wait_in_queue <label>: stay until the queue entry has merged or left the
# queue, then exit. Returning at "queued" left the wait to the caller, who
# wrote a poll of their own instead of running the waiter pr-merge.sh names,
# and that poll read a field gh pr view does not have.
#
# This polls the two facts the wait is about, state and isInMergeQueue, and
# nothing else. pr-status.sh --watch is the wrong waiter here: its NEXT ladder
# ranks rebase, fix-ci, resolve-threads and address-comments above the
# queued-entry `wait`, so it returns while the entry is still queued and may
# still merge (a reviewer's "LGTM" after enqueueing is enough). Once the entry
# has left the queue, or the wait runs out, pr-status.sh names the next step.
wait_in_queue() {
  local label="$1" last_ok=1 out_seen=0 step q f state="" inq=""
  start_wait
  while :; do
    if q=$(outcome "$WAIT_READ_MAX") && f=$(printf '%s' "$q" | jq -er '.data.repository.pullRequest
          | [ .state, (.isInMergeQueue | tostring) ] | @tsv'); then
      last_ok=1
      IFS=$'\t' read -r state inq <<EOF
$f
EOF
      if [ "$state" = "MERGED" ]; then
        merged_head_check "$q"
        printf 'pr-merge: %s#%s merged (%s)\n' "$REPO" "$PR" "$label"
        exit 0
      fi
      if [ "$inq" != "true" ]; then
        # GitHub can put a dropped entry back by itself while auto-merge is
        # still armed (references/merge-gate-watcher.md), and re-queueing by
        # hand would cancel that run. So a read outside the queue counts only
        # once the next read confirms it.
        out_seen=$((out_seen + 1))
        if [ "$out_seen" -ge 2 ]; then
          printf 'pr-merge: %s#%s left the merge queue without merging (state=%s)\n' \
            "$REPO" "$PR" "$state" >&2
          drop_report >&2
          echo "The gate of the pull request:" >&2
          "$SCRIPT_DIR/pr-status.sh" -R "$REPO" "$PR" >&2
          exit 1
        fi
      else
        out_seen=0
      fi
    else
      # One failed read is not an outcome; the next poll may succeed.
      last_ok=0
    fi
    step=$(next_step)
    [ "$step" -ge 1 ] || break
    sleep "$step"
    WAITED=$((WAITED + step))
  done
  if [ "$last_ok" = "0" ]; then
    printf 'pr-merge: %s#%s: the wait ran out and the last read of the pull request failed; check it before reporting anything:\n    gh pr view %s --repo %s --json state,mergedAt\n' \
      "$REPO" "$PR" "$PR" "$REPO" >&2
    exit 2
  fi
  if [ "$out_seen" -ge 1 ]; then
    printf 'pr-merge: %s#%s was outside the merge queue at the last read (state=%s) when the wait ran out; gate:\n' \
      "$REPO" "$PR" "$state" >&2
    "$SCRIPT_DIR/pr-status.sh" -R "$REPO" "$PR" >&2
    exit 1
  fi
  printf 'pr-merge: %s#%s is still in the merge queue after %ss; gate:\n' "$REPO" "$PR" "$WAIT_MAX" >&2
  "$SCRIPT_DIR/pr-status.sh" -R "$REPO" "$PR" >&2
  time_over_note queued
  exit "$EXIT_TIME_OVER"
}

# --wait on a waiting step: re-read the gate every --interval seconds until it
# answers something else. Without this, `--wait` covered only the entry this
# call itself queued, and every other waiting step — an entry queued earlier,
# a bot review in flight, a non-required check still running — returned exit
# 1 at once, so the caller wrote a poll loop of their own (#496).
#
# Only the waiting steps are waited out. merge goes on to the merge below; an
# entry that is already queued goes to wait_in_queue and is not enqueued again
# (that would restart its checks); any other step is the caller's, and ends
# the call with exit 1 as without --wait.
#
# request-review is the caller's step only once the checks have settled.
# While checks_settled is false it is waited out like a waiting step — the
# same field pr-status.sh --watch holds on for request-review (#186). The
# review demand can still resolve on its own before the checks finish: an
# approval that a workflow posts after the quality gates pass, which is how
# lufox-digital/t3x-rte_ckeditor_image#1013 sat at request-review with the
# attestation on its head until such an approval arrived at 07:35Z, and the
# gate answered merge at 07:49Z; --wait had already exited 1 at 07:04Z.
# Waiting here opens no gate: the next read decides, and once the checks have
# settled a request-review still ends the call with exit 1. A required
# context that never reports keeps checks_settled false, so such a wait runs
# until --max-wait and ends there.
#
# Under --self-reviewed, a request-review that appears while
# waiting is attested as on the first read (once per call) when its reason is
# one the flag accepts, the caller is the PR's human author, and the head is
# still the head the call started on (START_HEAD). An attestation is never
# minted mid-wait for a head the operator may not have seen: a new head
# ends the call with exit 2 (match_head_check). Only the pushed head
# after a stale first read is waited for; START_HEAD is still the old one, so the
# call ends there with exit 1 and says to run the same command again.
#
# A dry run waits for nothing: it reports what the gate answers now.
#
# --request-coderabbit adds one more step to wait on: any request-review with
# no review on the head while CodeRabbit refused THIS head as rate limited.
# That is not proof that CodeRabbit's is the only review missing (a Copilot
# demand reads the same); the request costs one comment and opens no gate.
# CodeRabbit does not resume a refused head by itself, so without a new
# `@coderabbitai review` the wait could only run out (measured on
# netresearch/terraform-provider-ad#66: 90 minutes of "Review rate limited").
# The call waits for the reset the notice names plus CR_MARGIN, reading the
# gate every max(--interval, 120 s) on the way, so a merge, a push, a closed PR
# or new comments are acted on as --wait does. At the target it posts the
# request once (cr_request); while CodeRabbit then reviews, pr-status.sh reads
# the head as in-progress and the wait holds. When CodeRabbit refuses the
# request again without moving the reset, the call ends (exit 1): posting again
# at the same reset would only be refused again.
GATE_WAITED=0; SR_MID=0
CR_STATE=""; CR_RETRY_AT=""; CR_TARGET=""; CR_HEAD=""
CR_POSTED=""; CR_DRAFT_SAID=""; CR_WAIT_SAID=""; CR_LAG_SAID=""
CR_OPEN=0; CR_ANSWERED=0

# cr_read: what the last gate read says about CodeRabbit, for
# --request-coderabbit only. CR_STATE is
#   retry    request-review, no review on the head, CodeRabbit refused this
#            head as rate limited and the reset is known: post after CR_TARGET
#   hold     the same as retry while a check is still running: wait every
#            --interval, post nothing yet
#   inflight request-review, no review on the head, CodeRabbit is reviewing it
#   draft    a draft whose head CodeRabbit refused: never posted, reported
#   ""       anything else; the flag changes nothing
# Placeholders instead of empty fields: a tab is IFS whitespace, so an empty
# field would collapse and shift the ones after it.
cr_read() {
  local f verdict reviewed draft epoch nfail npending nbusy
  CR_STATE=""; CR_RETRY_AT=""; CR_TARGET=""; CR_HEAD=""
  [ "$REQUEST_CR" = "1" ] || return 0
  f=$(printf '%s' "$STATUS" | jq -er '
    [ (.coderabbit_on_head // "none"),
      ((.has_review_on_head // false) | tostring),
      ((.draft // false) | tostring),
      (.headOid // "-"),
      (.coderabbit_retry_at // "-"),
      ((.coderabbit_retry_at // "") as $r
       | if $r == "" then "-" else (try ($r | fromdateiso8601 | tostring) catch "-") end),
      ((.checks.failing // []) | length | tostring),
      ((.checks.pending // 0) | tostring),
      ((.checks.not_started_busy_runs // []) | length | tostring)
    ] | @tsv') || return 0
  IFS=$'\t' read -r verdict reviewed draft CR_HEAD CR_RETRY_AT epoch nfail npending nbusy <<EOF
$f
EOF
  if [ "$verdict" = "rate-limited" ] && [ "$draft" = "true" ]; then
    CR_STATE=draft
    return 0
  fi
  [ "$ACTION" = "request-review" ] && [ "$reviewed" = "false" ] || return 0
  case "$verdict" in
    in-progress) CR_STATE=inflight ;;
    # The ladder answers request-review while checks still run, so the
    # request waits for them: on a red check the head needs a push, and a
    # review of it would spend the hourly allowance on a head about to go.
    # Only a check that is actually running holds, as in the ladder's draft
    # branch: with no checks at all, or a required context that never
    # reports, checks_settled stays false for good and would hold for ever.
    rate-limited)
      [[ "$epoch" =~ ^[0-9]+$ ]] && [ "$nfail" = "0" ] || return 0
      if [ "$npending" != "0" ] || [ "$nbusy" != "0" ]; then
        CR_STATE=hold
      else
        CR_STATE=retry; CR_TARGET=$((epoch + CR_MARGIN))
      fi ;;
    *) ;;
  esac
}

# checks_unsettled_review: the last read is request-review while the checks
# have not settled — checks_settled, the field pr-status.sh --watch holds on
# for the same step. Only an explicit false holds: a status without the field
# keeps the old answer (exit 1).
checks_unsettled_review() {
  [[ "$ACTION" = "request-review" ]] || return 1
  printf '%s' "$STATUS" | jq -e '.checks_settled == false' >/dev/null 2>&1
}

# Said once per call: a draft is not merged, so the request would spend the
# hourly allowance without a merge at the end.
cr_draft_note() {
  [ "$CR_STATE" = "draft" ] && [ -z "$CR_DRAFT_SAID" ] || return 0
  CR_DRAFT_SAID=1
  printf 'pr-merge: --request-coderabbit: %s#%s is a draft, and this call posts no @coderabbitai review on a draft. Mark it ready (gh pr ready %s --repo %s) and run this again.\n' \
    "$REPO" "$PR" "$PR" "$REPO" >&2
}

# rerun_advice: after a wait, a request-review on another head than the one
# the call started on gets no attestation (see above); say that the same
# command, run again, posts it. Used by both exits that end such a wait: the
# refusal below and the --max-wait exit, which request-review reaches while
# the checks have not settled.
rerun_advice() {
  # A re-run posts nothing while the review decision keeps the attestation
  # inert (see self_review_attest), so it is not offered then.
  if [[ "$WAIT" = "1" && "$GATE_WAITED" = "1" ]] && self_review_due other \
     && ! printf '%s' "$STATUS" | jq -e '(.reviewDecision // "") | IN("REVIEW_REQUIRED", "CHANGES_REQUESTED")' >/dev/null 2>&1; then
    printf 'pr-merge: --self-reviewed posted no attestation: request-review appeared while waiting on another head than the one this call started on, and the attestation is posted only for that start head. Run the same command again to post it for %s and merge.\n' \
      "$(printf '%s' "$STATUS" | jq -r '(.headOid // "") | .[0:12]' 2>/dev/null)" >&2
  fi
}

# rules-unavailable says that one read of the branch rules failed, which is no
# state of the pull request. GitHub leaves single requests unanswered, so --wait
# reads again. A read that fails RULES_MISSES_MAX times in a row is the caller's
# step: a token without access to the rules never gets an answer.
gate_waitable() {
  is_waiting "$ACTION" && return 0
  [[ "$ACTION" = "rules-unavailable" && "$RULES_MISSES" -lt "$RULES_MISSES_MAX" ]] && return 0
  checks_unsettled_review && return 0
  case "$CR_STATE" in retry|hold|inflight) return 0 ;; *) return 1 ;; esac
}

# cr_comments [soft]: one REST read of the PR comments, for the refusal of
# CR_HEAD that names CR_RETRY_AT. Sets CR_OPEN and CR_ANSWERED: the requests by
# anyone but CodeRabbit created at or after the reset, split by whether a
# CodeRabbit bot comment written or edited after the request says "rate
# limited" (case-insensitive). Such a comment is the refusal of that request;
# any other later CodeRabbit write ("Review triggered.", "Review finished.", a
# chat reply) means it was not refused, and the request stays open.
# pr-status.sh reads a request as in-progress until any CodeRabbit write after
# it, while this read closes it only on a "rate limited" one; the reset filter
# matters only when the two reads disagree (a lagging read): it keeps a request made into the limit, before the reset,
# from counting. A failed read ends the call (exit 2) and is not retried;
# with "soft" it returns 1 instead and sets nothing.
cr_comments() {
  local soft="${1:-}" err comments counts why
  err=$(mktemp)
  if ! comments=$(gh api "repos/$REPO/issues/$PR/comments?per_page=100" --paginate \
        --jq '.[] | {u: .user.login, t: .user.type, c: .created_at, e: .updated_at, b: .body}' 2>"$err") \
     || ! counts=$(printf '%s' "$comments" | jq -rs --arg reset "$CR_RETRY_AT" '
          ([.[] | select((.u // "") | test("^coderabbitai"; "i"))
                | select(.t == "Bot")
                | select((.b // "") | test("rate limited"; "i"))
                | (.e // .c // "")]) as $refusals
          | [.[] | select((.u // "") | test("^coderabbitai"; "i") | not)
                 | select((.b // "") | test("@coderabbitai (full )?review"))
                 | select((.c // "") >= $reset)
                 | (.c // "") as $asked
                 | ([$refusals[] | select(. > $asked)] | length == 0)]
          | "\(map(select(.)) | length) \(map(select(. | not)) | length)"' 2>>"$err") \
     || ! [[ "$counts" =~ ^[0-9]+\ [0-9]+$ ]]; then
    why=$(tr '\n' ' ' < "$err"); rm -f "$err"
    if [ "$soft" = "soft" ]; then
      printf 'pr-merge: could not read the comments of %s#%s, so whether CodeRabbit refused the request is unknown; reading again at the next step: %s\n' \
        "$REPO" "$PR" "${why:-unexpected answer}" >&2
      return 1
    fi
    die "--request-coderabbit: could not read the comments of $REPO#$PR, so whether a review request is already on its way is unknown; nothing posted: ${why:-unexpected answer}"
  fi
  rm -f "$err"
  CR_OPEN=${counts% *}; CR_ANSWERED=${counts#* }
}

cr_refused_again() {
  printf 'pr-merge: not merging %s#%s — CodeRabbit refused the @coderabbitai review request for %s again, and the reset its notice names (%s) has not moved; read its reply on the PR before requesting again\n' \
    "$REPO" "$PR" "${CR_HEAD:0:12}" "$CR_RETRY_AT" >&2
  exit 1
}

# cr_request: post `@coderabbitai review` once for the refusal of CR_HEAD that
# names CR_RETRY_AT. The gate read can lag a comment by a poll, and a restarted
# call knows nothing of an earlier one, so cr_comments reads first: an open
# request means one is on its way (no post, keep waiting); a refused one
# with no open one means CodeRabbit refused it at this same reset, the
# restarted form of cr_refused_again. A failed post ends the call (exit 2) and
# is not retried.
cr_request() {
  local key="$CR_HEAD $CR_RETRY_AT" err why
  [ "$key" != "$CR_POSTED" ] || return 0
  cr_comments
  CR_POSTED=$key
  if [ "$CR_OPEN" -gt 0 ]; then
    printf 'pr-merge: %s#%s already carries an @coderabbitai review request made after the reset %s that CodeRabbit has not refused — not posting another\n' \
      "$REPO" "$PR" "$CR_RETRY_AT" >&2
    return 0
  fi
  [ "$CR_ANSWERED" -eq 0 ] || cr_refused_again
  # The comment read takes time of its own: a request posted after --max-wait
  # ran out would go unwatched, so the budget is checked again here.
  local left=$((WAIT_MAX - WAITED))
  [ $((DEADLINE - SECONDS)) -lt "$left" ] && left=$((DEADLINE - SECONDS))
  if [ "$left" -lt 1 ]; then
    printf 'pr-merge: no @coderabbitai review posted on %s#%s — --max-wait ran out during the comment read\n' \
      "$REPO" "$PR" >&2
    return 0
  fi
  err=$(mktemp)
  if ! gh pr comment "$PR" --repo "$REPO" --body '@coderabbitai review' >/dev/null 2>"$err"; then
    why=$(tr '\n' ' ' < "$err"); rm -f "$err"
    die "--request-coderabbit: posting @coderabbitai review on $REPO#$PR failed (not retried): $why"
  fi
  rm -f "$err"
  printf 'pr-merge: posted @coderabbitai review for %s on %s#%s (the rate-limit reset was %s)\n' \
    "${CR_HEAD:0:12}" "$REPO" "$PR" "$CR_RETRY_AT" >&2
}

# The step while waiting for the reset: one gate read every max(--interval,
# 120 s), so the wait sees a merge or a push without spending a read every
# --interval on a reset that is often an hour away.
CR_STEP=$WAIT_INTERVAL
[ "$CR_STEP" -ge 120 ] || CR_STEP=120

# self_review_due [same|other]: the last read is a request-review that
# --self-reviewed would attest — a reason it accepts, a caller who is the PR's
# human author — on the head the call started on (same) or on another head
# (other). Read from the gate JSON, so no gh call is made for the rest.
self_review_due() {
  [ "$SELF_REVIEWED" = "1" ] && [ "$ACTION" = "request-review" ] && [ -n "$START_HEAD" ] || return 1
  printf '%s' "$STATUS" | jq -e --arg start "$START_HEAD" --arg want "$1" '
    ((.next.reason // "") | IN("review-required", "bot-review-unsatisfiable"))
    and (.viewer_is_author == true) and ((.author_is_bot // false) | not)
    and (((.headOid // "") == $start) == ($want == "same"))' >/dev/null 2>&1
}

# A merge queue rejects --delete-branch outright; whether the branch is deleted
# after a queued merge depends on delete_branch_on_merge (read below). On a pull
# request from a FORK the head branch is not ours to delete: `gh` happily deletes it when the token carries push rights
# through maintainerCanModify, and the contributor loses the branch their work
# is on — the one case where the flag destroys somebody else's state rather
# than tidying our own.
# Third case: the head branch is the BASE of another open pull request. Deleting
# it CLOSES that pull request — and a closed pull request's base cannot be
# retargeted, so recovery is pushing the branch back, reopening, retargeting and
# deleting again, in that order. (GitHub documents retargeting dependent pull
# requests when a merged head branch is deleted; on
# netresearch/ldap-selfservice-password-changer#685 it closed instead, so the
# branch is kept rather than the documented behaviour trusted.)
#
# An empty answer from a FAILED query would look exactly like "nothing is
# stacked", so the query's exit status decides, and a failure keeps the branch.
#
# --wait calls this before the first wait too: the refusal does not depend on
# the checks, and two calls sat out the checks of
# lufox-digital/t3x-lf-http-guard#83 and #90 before it came (2026-12-26).
TMPERR=$(mktemp)
trap 'rm -f "$TMPERR"; rm -rf "$QC_DIR"' EXIT
stacked_gate() {
  STACKED=""
  STACKED_UNKNOWN=""
  RETARGET_CMDS=()
  # The query also runs for a merge queue. The queue never takes --delete-branch,
  # but whether delete_branch_on_merge (below) deletes the branch after a queued
  # merge is not documented, so the queue is treated like a direct merge: a
  # refusal that was not needed costs a retarget, a merge that closes the
  # children cannot be undone.
  if [ "$CROSS" != "true" ]; then
    if [ -z "$HEADREF" ]; then
      # Nothing to ask about: an older pr-status.sh that does not report the head
      # branch leaves the same doubt a failed query does, and is answered the
      # same way.
      STACKED_UNKNOWN="pr-status.sh reported no head branch"
    # --limit: gh pr list stops at 30 by default, and a child past the limit
    # would be neither retargeted nor named.
    elif ! STACKED=$(gh pr list --repo "$REPO" --base "$HEADREF" --state open --limit 1000 \
        --json number --jq '[.[].number | "#" + tostring] | join(" ")' 2>"$TMPERR"); then
      STACKED=""
      STACKED_UNKNOWN=$(tr '\n' ' ' < "$TMPERR")
      [ -n "$STACKED_UNKNOWN" ] || STACKED_UNKNOWN="gh pr list failed"
    fi
  fi

  # Withholding --delete-branch keeps nothing when the repository deletes merged
  # head branches itself: with delete_branch_on_merge on, GitHub deletes the
  # branch whatever the flag says, and every open pull request based on it is
  # closed (#460). So when anything is, or may be, stacked on this branch, the
  # setting decides. A failed read of the setting is not "off".
  if [ -n "$STACKED" ] || [ -n "$STACKED_UNKNOWN" ]; then
    # GraphQL, not REST: repos/<o>/<r> leaves delete_branch_on_merge out for a
    # caller without admin rights, while deleteBranchOnMerge answers at read
    # permission.
    # shellcheck disable=SC2016  # $owner/$name are GraphQL variables, not shell
    AUTODEL=$(gh api graphql -f owner="${REPO%%/*}" -f name="${REPO##*/}" -f query='
      query($owner:String!,$name:String!){ repository(owner:$owner,name:$name){ deleteBranchOnMerge } }' \
      --jq '.data.repository.deleteBranchOnMerge' 2>"$TMPERR") \
      || die "could not read delete_branch_on_merge of $REPO, so whether merging deletes $HEADREF is unknown: $(tr '\n' ' ' < "$TMPERR")"
    # Only a literal answer counts: `null` or an empty line is not "off".
    case "$AUTODEL" in
      true|false) ;;
      *) die "delete_branch_on_merge of $REPO read as '${AUTODEL}', neither true nor false, so whether merging deletes $HEADREF is unknown" ;;
    esac
    # A deletion rule (rulesets) or classic protection with allow_deletions off
    # keeps the branch from being deleted automatically: then its children need
    # nothing (develop -> main in git-flow). "protected" alone is not that: a
    # ruleset that only requires checks also makes a branch protected.
    # rules/branches answers at read permission; classic protection only to an
    # admin, so for a protected head whose classic protection cannot be read the
    # outcome is unknown, and nothing is merged or retargeted on a guess.
    HEADKEPT=""
    if [ "$AUTODEL" = "true" ] && [ -n "$HEADREF" ]; then
      HEADENC=$(printf '%s' "$HEADREF" | jq -sRr @uri)
      DELRULE=$(gh api "repos/$REPO/rules/branches/$HEADENC" --paginate \
          --jq '[.[] | select(.type == "deletion")] | length' 2>"$TMPERR") \
        || die "could not read the rules of $HEADREF, so whether merging deletes it is unknown: $(tr '\n' ' ' < "$TMPERR")"
      if [ "$(printf '%s\n' "$DELRULE" | awk '{s += $1} END {print s + 0}')" -gt 0 ]; then
        HEADKEPT="a deletion rule"
      else
        HEADPROT=$(gh api "repos/$REPO/branches/$HEADENC" --jq .protected 2>"$TMPERR") \
          || die "could not read whether $HEADREF is protected, so whether merging deletes it is unknown: $(tr '\n' ' ' < "$TMPERR")"
        if [ "$HEADPROT" = "true" ]; then
          if ALLOWDEL=$(gh api "repos/$REPO/branches/$HEADENC/protection" --jq '.allow_deletions.enabled' 2>"$TMPERR"); then
            case "$ALLOWDEL" in
              false) HEADKEPT="classic branch protection" ;;
              true) ;;
              *) die "the classic protection of $HEADREF read allow_deletions as '${ALLOWDEL}'" ;;
            esac
          elif grep -q 'Branch not protected' "$TMPERR"; then
            # Protected by a ruleset only, and no deletion rule (read above):
            # nothing keeps the branch.
            :
          else
            if [ -n "$STACKED_UNKNOWN" ]; then
              die "not merging: $HEADREF is protected, whether its protection forbids deletion could not be read (classic protection needs admin rights), and the pull requests based on it could not be listed: $STACKED_UNKNOWN"
            fi
            die "not merging: $HEADREF is protected, and whether its protection forbids deletion could not be read (classic protection needs admin rights). If it does, merge by hand; if not, retarget $STACKED to $BASEREF first."
          fi
        elif [ "$HEADPROT" != "false" ]; then
          die "the protection of $HEADREF read as '${HEADPROT}', neither true nor false"
        fi
      fi
      [ -n "$HEADKEPT" ] && AUTODEL=kept
    fi
    if [ "$AUTODEL" = "true" ]; then
      if [ -n "$STACKED_UNKNOWN" ]; then
        die "not merging: $REPO deletes merged head branches (delete_branch_on_merge: true), and whether open pull requests are based on ${HEADREF:-(unknown)} could not be checked: $STACKED_UNKNOWN"
      fi
      [ -n "$BASEREF" ] || die "pr-status.sh reported no base branch, so the stacked pull requests ($STACKED) have no retarget target"
      for child in $STACKED; do
        RETARGET_CMDS+=("${child#\#}")
      done
      if [ "$RETARGET" != "1" ]; then
        {
          printf 'pr-merge: not merging %s#%s — %s deletes merged head branches (delete_branch_on_merge: true),\n' "$REPO" "$PR" "$REPO"
          printf '  which would close the open pull requests based on %s: %s.\n' "$HEADREF" "$STACKED"
          printf '  Retarget them first:\n'
          # %q: the base branch name is remote data, and this line is meant to
          # be pasted into a shell.
          for child in "${RETARGET_CMDS[@]}"; do
            printf '    '; printf '%q ' gh pr edit "$child" --repo "$REPO" --base "$BASEREF"; printf '\n'
          done
          printf '  or run this script again with --retarget-stacked, which does that before merging.\n'
        } >&2
        # 2, not 1: waiting does not open this gate, so a sweep that retries
        # exit 1 on its next pass would wait out its whole timeout in silence.
        exit 2
      fi
    fi
  fi
}

cr_read; cr_draft_note
if [ "$WAIT" = "1" ] && [ "$DRY" != "1" ] && gate_waitable && [ "$INQUEUE" != "true" ]; then
  # A failed read is left to the check after the wait, so that it cannot end a
  # long wait early.
  if [[ -n "$HEADREF" ]] \
     && [[ -n "$(gh pr list --repo "$REPO" --base "$HEADREF" --state open --limit 1 --json number --jq '.[].number' 2>/dev/null)" ]]; then
    # In a subshell: only the refusal that names the pull requests ends the
    # call here. Every other exit of the gate is a read that failed.
    EARLY=$( (stacked_gate) 2>&1 ) || case "$EARLY" in
      *"which would close the open pull requests based on"*) printf '%s\n' "$EARLY" >&2; exit 2 ;;
    esac
  fi
  start_wait
  gate_ok=1; shown=""
  while :; do
    if [ "$gate_ok" = "1" ]; then
      gate_waitable && [ "$INQUEUE" != "true" ] || break
      step_failures_stop
      if [ "$ACTION: $WHY" != "$shown" ]; then
        shown="$ACTION: $WHY"
        printf 'pr-merge: waiting on %s#%s — %s\n' "$REPO" "$PR" "$shown" >&2
      fi
    fi
    step=$(next_step)
    if [ "$gate_ok" = "1" ] && [ "$CR_STATE" = "retry" ] && [ "$CR_POSTED" = "$CR_HEAD $CR_RETRY_AT" ]; then
      # Requested (by this call or before it) and the gate still shows the
      # refusal at the same reset. Only a later CodeRabbit comment saying "rate
      # limited" makes that a second refusal; without one the gate read lags the
      # request, and the next step reads again (one REST read per such step).
      if cr_comments soft; then
        [ "$CR_OPEN" -eq 0 ] && [ "$CR_ANSWERED" -gt 0 ] && cr_refused_again
      fi
      if [ "$CR_LAG_SAID" != "$CR_HEAD $CR_RETRY_AT" ]; then
        CR_LAG_SAID="$CR_HEAD $CR_RETRY_AT"
        printf 'pr-merge: the gate still shows the refusal of %s, but CodeRabbit has not refused the request in a comment — reading again\n' \
          "${CR_HEAD:0:12}" >&2
      fi
    elif [ "$gate_ok" = "1" ] && [ "$CR_STATE" = "retry" ]; then
      now=$(date +%s)
      left=$((WAIT_MAX - WAITED))
      [ $((DEADLINE - SECONDS)) -lt "$left" ] && left=$((DEADLINE - SECONDS))
      if [ "$now" -ge "$CR_TARGET" ]; then
        # Posted only while time is left to watch the review it asks for.
        [ "$step" -ge 1 ] || break
        cr_request
        step=$(next_step)
      elif [ $((CR_TARGET - now)) -ge "$left" ]; then
        if [ "$CR_WAIT_SAID" != "$CR_HEAD $CR_RETRY_AT" ]; then
          CR_WAIT_SAID="$CR_HEAD $CR_RETRY_AT"
          printf 'pr-merge: CodeRabbit refused %s as rate limited until %s plus %ss, past what is left of --max-wait (%ss); no request will be posted in this call — waiting for other events only\n' \
            "${CR_HEAD:0:12}" "$CR_RETRY_AT" "$CR_MARGIN" "$left" >&2
        fi
      else
        step=$CR_STEP
        [ $((CR_TARGET - now)) -lt "$step" ] && step=$((CR_TARGET - now))
        [ "$left" -lt "$step" ] && step=$left
        if [ "$CR_WAIT_SAID" != "$CR_HEAD $CR_RETRY_AT" ]; then
          CR_WAIT_SAID="$CR_HEAD $CR_RETRY_AT"
          printf 'pr-merge: CodeRabbit refused %s as rate limited; waiting until %s plus %ss (reading the gate every %ss), then posting @coderabbitai review\n' \
            "${CR_HEAD:0:12}" "$CR_RETRY_AT" "$CR_MARGIN" "$CR_STEP" >&2
        fi
      fi
    fi
    [ "$step" -ge 1 ] || break
    sleep "$step"
    WAITED=$((WAITED + step))
    GATE_WAITED=1
    if read_status soft; then gate_ok=1; draft_stop; cr_read; cr_draft_note; else gate_ok=0; CR_HOLD_LEFT=""; fi
    if [ "$gate_ok" = "1" ] && [ "$SR_MID" = "0" ] && self_review_due same; then
      SR_MID=1
      printf 'pr-merge: request-review appeared while waiting on %s, the head this call started on — attesting the self-review\n' \
        "${START_HEAD:0:12}" >&2
      self_review_attest; cr_read; cr_draft_note
    fi
  done
  if [ "$gate_ok" = "0" ]; then
    printf 'pr-merge: %s#%s: the wait ran out and the last read of the gate failed; read it before reporting anything:\n    pr-status.sh -R %s %s\n' \
      "$REPO" "$PR" "$REPO" "$PR" >&2
    exit 2
  fi
  if is_waiting "$ACTION" && [[ "$INQUEUE" != "true" ]]; then
    printf 'pr-merge: not merging %s#%s — still %s: %s after %ss\n' "$REPO" "$PR" "$ACTION" "$WHY" "$WAIT_MAX" >&2
    time_over_note
    exit "$EXIT_TIME_OVER"
  fi
  if gate_waitable && [ "$INQUEUE" != "true" ]; then
    printf 'pr-merge: not merging %s#%s — still %s: %s after %ss\n' "$REPO" "$PR" "$ACTION" "$WHY" "$WAIT_MAX" >&2
    rerun_advice
    exit 1
  fi
fi

if [ "$ACTION" != "merge" ]; then
  if [ "$WAIT" = "1" ] && [ "$DRY" != "1" ] && [ "$INQUEUE" = "true" ] && is_waiting "$ACTION"; then
    printf 'pr-merge: %s#%s is already in the merge queue — waiting for it, not enqueueing again: %s\n' \
      "$REPO" "$PR" "$WHY" >&2
    wait_in_queue "through the merge queue"
  fi
  # Merged by someone else, or by auto-merge, while this call waited for the
  # gate: the outcome the caller waited for, not a refusal.
  if [ "$GATE_WAITED" = "1" ] && [ "$PRSTATE" = "MERGED" ]; then
    printf 'pr-merge: %s#%s merged while waiting for the gate (not by this call)\n' "$REPO" "$PR"
    exit 0
  fi
  printf 'pr-merge: not merging %s#%s — %s: %s\n' "$REPO" "$PR" "$ACTION" "$WHY" >&2
  # The advice in WHY says to use --self-reviewed, which reads as if the flag
  # were missing. Under --wait it attests mid-wait only on the head the call
  # started on (see above), so a request-review that appeared on a pushed
  # head after a stale first read needs the same command again. Only where a re-run can attest: a reason
  # --self-reviewed accepts, and a caller who is the PR's human author (the
  # checks above refuse the rest).
  rerun_advice
  exit 1
fi

# pr-status reports the method it picked; fall back to the allowed list. Squash
# is excluded on purpose even when it is the only method the repo offers — in
# that case pr-status already answers `blocked` and we never get here.
METHOD=$(printf '%s' "$STATUS" | jq -r '.next.method // ""')
if [ -z "$METHOD" ]; then
  case ",$METHODS," in
    *,merge,*)  METHOD="--merge" ;;
    *,rebase,*) METHOD="--rebase" ;;
    *) die "repo allows only [$METHODS] — enable merge or rebase, squash is not used" ;;
  esac
fi

stacked_gate

# Before any retarget, so a refusal changes nothing.
step_failures_stop

if [ "${#RETARGET_CMDS[@]}" -gt 0 ]; then
  for child in "${RETARGET_CMDS[@]}"; do
    if [ "$DRY" = "1" ]; then
      printf '%q ' gh pr edit "$child" --repo "$REPO" --base "$BASEREF"; printf '\n'
      continue
    fi
    gh pr edit "$child" --repo "$REPO" --base "$BASEREF" >/dev/null 2>"$TMPERR" \
      || die "retargeting #$child to $BASEREF failed, nothing merged: $(tr '\n' ' ' < "$TMPERR")"
    # Read the base back: a retarget that did not land leaves the child on the
    # branch the merge is about to delete.
    NOW=$(gh pr view "$child" --repo "$REPO" --json baseRefName --jq .baseRefName 2>/dev/null) || NOW=""
    [ "$NOW" = "$BASEREF" ] \
      || die "#$child still reports base '${NOW:-unreadable}' after the retarget to $BASEREF, nothing merged"
    printf 'pr-merge: retargeted %s#%s to %s\n' "$REPO" "$child" "$BASEREF" >&2
  done
fi

CMD=(gh pr merge "$PR" --repo "$REPO" "$METHOD")
if [[ -n "$MATCH_HEAD" ]]; then
  CMD+=(--match-head-commit "$MATCH_HEAD")
elif [[ "$UNNAMED" == "1" ]]; then
  # GitHub refuses the merge when the head moved after the last read.
  CMD+=(--match-head-commit "$(jq -r '.headOid' <<<"$STATUS")")
fi
if [ "$QUEUE" != "true" ] && [ "$CROSS" != "true" ] && [ -z "$STACKED" ] && [ -z "$STACKED_UNKNOWN" ]; then
  CMD+=(--delete-branch)
fi

if [ "${#RETARGET_CMDS[@]}" -gt 0 ]; then
  # The children were retargeted above, and the repository deletes the branch.
  if [ "$DRY" = "1" ]; then
    printf 'pr-merge: dry-run — %s deletes %s on merge (delete_branch_on_merge); the commands above would retarget its dependent pull requests to %s\n' \
      "$REPO" "$HEADREF" "$BASEREF" >&2
  else
    printf 'pr-merge: %s deletes %s on merge (delete_branch_on_merge); its dependent pull requests now target %s\n' \
      "$REPO" "$HEADREF" "$BASEREF" >&2
  fi
elif [ -n "$STACKED" ] && [ "$AUTODEL" = "kept" ]; then
  printf 'pr-merge: keeping branch %s — %s keeps it from being deleted, so the pull requests based on it (%s) need nothing\n' \
    "$HEADREF" "$HEADKEPT" "$STACKED" >&2
elif [ -n "$STACKED" ]; then
  printf 'pr-merge: keeping branch %s — open pull requests are based on it: %s. Retarget them, then delete it.\n' \
    "$HEADREF" "$STACKED" >&2
elif [ -n "$STACKED_UNKNOWN" ]; then
  printf 'pr-merge: keeping branch %s — could not check for dependent pull requests: %s\n' \
    "${HEADREF:-(unknown)}" "$STACKED_UNKNOWN" >&2
fi

if [ "$DRY" = "1" ]; then
  printf '%q ' "${CMD[@]}"; printf '\n'
  exit 0
fi

OUT=$("${CMD[@]}" 2>&1); RC=$?
if [ "$RC" -ne 0 ]; then
  # A non-zero exit is no proof that nothing landed. `gh pr merge` can exit 1
  # after GitHub has merged the PR, for example with the bare output "EOF" when
  # the connection closes after the merge. The PR is read back once, so a merge
  # that happened is reported as merged; every other answer, a failed read
  # included, keeps the failure.
  GOT=""
  if Q=$(outcome "$WAIT_READ_MAX"); then
    GOT=$(printf '%s' "$Q" | jq -r '.data.repository.pullRequest.state // empty' 2>/dev/null)
  fi
  if [ "$GOT" = "MERGED" ]; then
    merged_head_check "$Q"
    printf 'pr-merge: %s#%s merged (%s)\n' "$REPO" "$PR" "$METHOD"
    printf 'pr-merge: note: gh pr merge exited %s with "%s", but the PR reads back as merged\n' \
      "$RC" "$(printf '%s' "$OUT" | tr '\n' ' ')" >&2
    exit 0
  fi
  printf 'pr-merge: %s#%s failed: %s\n' "$REPO" "$PR" "$(printf '%s' "$OUT" | tr '\n' ' ')" >&2
  exit 2
fi

# Exiting 0 is not proof that anything happened. On a repository with a merge
# queue, `gh pr merge --merge` prints its usual success line and adds NOTHING to
# the queue when an auto-merge request is already attached to the PR: the
# pending request swallows the enqueue. Observed twice on one repository —
# immediately after the call `isInMergeQueue` was false and the queue was empty;
# after `gh pr merge <n> --disable-auto` the identical call put the PR at
# position 1. Relaying the exit status as "queued" asserted a state that did not
# exist and cost hours of misdiagnosis, so the outcome is read back before it is
# claimed. This script reports; clearing the auto-merge request is the caller's
# decision, not a side effect of asking to merge.
#
# A queue entry is registered asynchronously, so the first read can legitimately
# answer false for an entry that lands a second later. The poll is bounded: a PR
# that has not appeared by then does not appear on its own, and a longer wait
# would be paid by every successful merge too.
STATE=""; INQ=""; AUTOBY="-"; PROBED=0; ATTEMPT=0
while :; do
  ATTEMPT=$((ATTEMPT + 1))
  if Q=$(outcome) && F=$(printf '%s' "$Q" | jq -er '.data.repository.pullRequest
        | [ .state, (.isInMergeQueue | tostring),
            (.autoMergeRequest.enabledBy.login // "-") ] | @tsv'); then
    IFS=$'\t' read -r STATE INQ AUTOBY <<EOF
$F
EOF
    PROBED=1
    if [[ "$STATE" == "MERGED" ]]; then
      merged_head_check "$Q"
      break
    fi
    # Keyed on what the PR reports, not on the repo-level QUEUE flag: an entry
    # that exists is an entry, whatever the configuration said a moment ago.
    [ "$INQ" = "true" ] && break
  fi
  [ "$ATTEMPT" -ge 5 ] && break
  sleep 2
done

if [ "$STATE" = "MERGED" ]; then
  printf 'pr-merge: %s#%s merged (%s)\n' "$REPO" "$PR" "$METHOD"
  exit 0
fi
if [ "$INQ" = "true" ]; then
  printf 'pr-merge: %s#%s queued (%s, strategy set by the queue)\n' "$REPO" "$PR" "$METHOD"
  if [ "$WAIT" = "1" ]; then
    wait_in_queue "$METHOD, through the merge queue"
  fi
  # Name the waiter at the moment it is needed. Without it the next step was a
  # hand-written poll on `gh pr view --json isInMergeQueue` -- a field that
  # exists only in GraphQL, so every poll failed with `Unknown JSON field`.
  # pr-status.sh --watch holds on a queued entry (`wait`) and returns once the
  # PR is merged (`none`) or has dropped out (the next actionable step).
  printf '  wait with: %q -R %q %q --watch   (returns when merged or dropped from the queue)\n' \
    "$SCRIPT_DIR/pr-status.sh" "$REPO" "$PR"
  exit 0
fi

# Nothing landed. A probe that failed is kept apart from a probe that succeeded
# and saw nothing: an unreachable API says something about the request, not
# about the PR, and folding the two together would put a transport failure on
# the record as a fact about GitHub state. Both exit 2 — what this block exists
# for is to stop reporting an outcome that was never confirmed.
if [ "$PROBED" = "0" ]; then
  {
    printf 'pr-merge: %s#%s: the merge call exited 0 but the outcome could not be\n' "$REPO" "$PR"
    printf '  read back — %d GraphQL attempt(s) failed. Whether it merged or was\n' "$ATTEMPT"
    printf '  enqueued is unknown; establish that before reporting anything:\n'
    printf '    gh pr view %s --repo %s --json state,mergedAt\n' "$PR" "$REPO"
  } >&2
  exit 2
fi

if [ "$QUEUE" = "true" ]; then
  OBSERVED="not in the merge queue (state=$STATE, isInMergeQueue=$INQ)"
else
  OBSERVED="not merged (state=$STATE)"
fi
{
  printf 'pr-merge: %s#%s failed: gh pr merge %s exited 0 but the PR is %s\n' \
    "$REPO" "$PR" "$METHOD" "$OBSERVED"
  if [ "$AUTOBY" != "-" ]; then
    printf '  An auto-merge request enabled by %s is attached to this PR. A pending\n' "$AUTOBY"
    printf '  auto-merge request swallows the enqueue: the call succeeds, the queue\n'
    printf '  stays empty, and neither gh pr checks nor mergeStateStatus shows it.\n'
    printf '  Clear it, then run this script again:\n'
    printf '    gh pr merge %s --repo %s --disable-auto\n' "$PR" "$REPO"
  else
    printf '  No auto-merge request is attached, so the usual cause (a pending one\n'
    printf '  swallowing the enqueue) is ruled out here. Re-read the gate before\n'
    printf '  retrying:\n'
    printf '    pr-status.sh -R %s %s\n' "$REPO" "$PR"
  fi
} >&2
exit 2
