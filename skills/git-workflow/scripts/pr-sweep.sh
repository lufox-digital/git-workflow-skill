#!/usr/bin/env bash
# pr-sweep.sh — drive a list of pull requests to merge, and stop on anything
# it was not told how to handle.
#
# Why this exists: pr-status.sh --watch follows ONE pull request. A sweep over
# twenty or more PRs in many repositories kept being hand-written, and the
# hand-written drivers dispatched on a few actions and sent everything else to
# a default "keep waiting" branch. Two of them sat silent for four hours with
# `NEXT: request-review` on their PRs, because that action fell into the
# default branch. Here the default branch STOPS: only the actions listed below
# are handled, and every other value — including one pr-status.sh adds in a
# later version — ends the sweep with a line in the attention file.
#
# Usage:
#   pr-sweep.sh [--interval SEC] [--timeout SEC] [--attention FILE] LISTFILE
#
#   LISTFILE     one `owner/repo number [SHA]` per line; `#` starts a comment,
#                blank lines are ignored. SHA is the commit whose diff was
#                reviewed, all 40 lowercase hex characters. Only a line with a SHA waits
#                on request-review, see below
#   --interval   seconds between passes (default 480)
#   --timeout    overall limit in seconds (default 14400, i.e. 4 h)
#   --attention  file the attention lines are written to; it is truncated at
#                start (default LISTFILE.attention)
#
# The next line is read by merge-gate hooks: a copy that carries it compares the
# SHA of each list line with the head before it merges. Do not reword it.
# list-fields: repo number head-sha
#
# Each pass runs `pr-status.sh -R owner/repo N --json` once per PR that is not
# finished yet and dispatches on `.state` and `.next.action`, never on prose:
#
#   .state MERGED                    done
#   merge                            pr-merge.sh -R owner/repo N; rc 0 enqueued
#                                    or merged, rc 1 gate shut (next pass
#                                    reads again), anything else: attention.
#                                    Held while the draft state ended less than
#                                    PR_MERGE_CODERABBIT_START_MAX seconds ago
#                                    (default 120) and CodeRabbit, which starts
#                                    only then, has no result for the head yet
#   wait, await-review,
#   await-checks, await-capacity     keep waiting
#   request-review while
#   .checks_settled is false, on a
#   line with a SHA                  keep waiting, as pr-merge.sh --wait does:
#                                    the approval can still arrive, for example
#                                    from a workflow that approves after the
#                                    checks pass. A required context that never
#                                    reports keeps the checks unsettled, so such
#                                    a wait ends at --timeout (exit 4)
#   rules-unavailable, or a failed
#   pr-status.sh read                keep waiting once; on the second
#                                    consecutive pass: attention
#   anything else                    attention — any other request-review, a
#                                    closed PR,
#                                    stuck-queue-entry (re-enqueue once is a
#                                    judgement call, not a loop step), an
#                                    action this script does not know
#
# A second `merge` for a PR whose earlier pr-merge.sh returned 0 is also an
# attention stop: the entry most likely left the merge queue, and re-queuing
# cancels a queue run that may still be in flight
# (references/merge-gate-watcher.md, "Re-queuing cancels the run already in
# flight"). pr-merge.sh --self-reviewed is never passed: the attestation is a
# statement about a diff somebody read.
#
# The sweep merges a PR at one head only: the SHA of its line or, on a line
# without one, .headOid of the first pr-status.sh read that succeeded. A push
# after the review is a diff nobody read, while the gate can still answer merge
# for it: a workflow that approves every head after its checks counts as a
# review on that head. So another head is an attention stop with both commits,
# whatever .next.action says; also for a PR that reads MERGED, because the
# other head was merged. Review the new head, put its SHA into the list and
# start the sweep again. Without a SHA the sweep cannot know whether the head
# it read first was reviewed; that is why such a line never waits on
# request-review. pr-merge.sh gets the head as --match-head, which refuses a push
# that lands between the read and the merge.
#
# An attention stop does not abort the pass: the remaining PRs are still read
# and merged, then the sweep exits. One log line per state change per PR, with
# a UTC timestamp; a poll that changes nothing prints nothing.
#
# Exit codes: 0 every PR merged (last line `ALL MERGED`), 2 usage or input
# error, 3 at least one PR needs attention, 4 overall timeout (the open PRs and
# their last action are printed).

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH

set -euo pipefail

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

INTERVAL=480; TIMEOUT=14400; ATTN=""; LIST=""
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() { printf 'pr-sweep: %s\n' "$1" >&2; exit 2; }
need() { [ $# -ge 2 ] && [ -n "${2:-}" ] || die "$1 requires a value"; }
is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

while [ $# -gt 0 ]; do
  case "$1" in
    --interval)  need "$@"; INTERVAL="$2"; shift 2 ;;
    --timeout)   need "$@"; TIMEOUT="$2"; shift 2 ;;
    --attention) need "$@"; ATTN="$2"; shift 2 ;;
    --version) skill_version; exit 0 ;;
    -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    -*) die "unknown flag: $1" ;;
    *)  [ -z "$LIST" ] || die "one list file only (got '$LIST' and '$1')"
        LIST="$1"; shift ;;
  esac
done

[ -n "$LIST" ] || die "usage: pr-sweep.sh [--interval SEC] [--timeout SEC] [--attention FILE] LISTFILE"
[ -f "$LIST" ] || die "list file not found: $LIST"
is_uint "$INTERVAL" || die "--interval must be a whole number of seconds (got '$INTERVAL')"
is_uint "$TIMEOUT"  || die "--timeout must be a whole number of seconds (got '$TIMEOUT')"
[ -n "$ATTN" ] || ATTN="$LIST.attention"

command -v jq >/dev/null || die "jq not found"
for s in pr-status.sh pr-merge.sh; do
  [ -x "$SCRIPT_DIR/$s" ] || die "$s not found next to this script"
done

# ------------------------------------------------------------ the list -----
PRS=()
declare -A SEEN=() REVIEWED=()
n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  line="${line%%#*}"
  r=""; num=""; sha=""; extra=""
  read -r r num sha extra <<<"$line" || true
  [ -z "$r" ] && continue
  [ -n "$num" ] && [ -z "$extra" ] || die "$LIST:$n: expected 'owner/repo number [SHA]', got '$line'"
  case "$r" in
    */*/*) die "$LIST:$n: '$r' is not owner/repo; pr-sweep.sh merges GitHub pull requests only, and a GitLab project (host/group/project) is read with pr-status.sh" ;;
    /*|*/) die "$LIST:$n: '$r' is not owner/repo" ;;
    */*) ;;
    *) die "$LIST:$n: '$r' is not owner/repo" ;;
  esac
  is_uint "$num" || die "$LIST:$n: '$num' is not a PR number"
  [[ -z "$sha" || "$sha" =~ ^[0-9a-f]{40}$ ]] \
    || die "$LIST:$n: '$sha' is not a commit SHA of 40 lowercase hex characters"
  key="$r#$num"
  if [ -n "${SEEN[$key]:-}" ]; then
    [[ "${REVIEWED[$key]:-}" == "$sha" ]] || die "$LIST:$n: $r $num is listed twice with different commits"
    continue
  fi
  SEEN[$key]=1
  [[ -z "$sha" ]] || REVIEWED[$key]="$sha"
  PRS+=("$key")
done < "$LIST"

# An empty list must not end in `ALL MERGED`: zero PRs merged is not every PR
# merged, and a sweep that was handed the wrong file would report success.
[ "${#PRS[@]}" -gt 0 ] || die "$LIST lists no pull requests"

: > "$ATTN" || die "cannot write the attention file $ATTN"

# ----------------------------------------------------------- the sweep -----
declare -A FINISHED=() LAST=() FAILS=() ENQUEUED=() HEAD=() HELD=()
CR_START_MAX="${PR_MERGE_CODERABBIT_START_MAX:-120}"
[[ "$CR_START_MAX" =~ ^(0|[1-9][0-9]*)$ ]] || CR_START_MAX=120
ERR="$(mktemp)"
trap 'rm -f "$ERR"' EXIT

ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# One line per change of state, keyed per PR: the same state on the next poll
# prints nothing, so the log stays readable over hours and every line in it is
# news.
note() { # note <pr> <state> <text>
  if [ "${LAST[$1]:-}" != "$2" ]; then
    printf '%s %s %s\n' "$(ts)" "$1" "$3"
    LAST[$1]="$2"
  fi
}

ATTENTION=0
attention() { # attention <pr> <text>
  printf '%s %s\n' "${1/\#/ }" "$2" >> "$ATTN"
  printf '%s %s ATTENTION: %s\n' "$(ts)" "$1" "$2"
  LAST[$1]="attention"
  FINISHED[$1]="attention"
  ATTENTION=1
}

probe_failed() { # probe_failed <pr> <reason>
  FAILS[$1]=$(( ${FAILS[$1]:-0} + 1 ))
  if [ "${FAILS[$1]}" -ge 2 ]; then
    attention "$1" "pr-status.sh unreadable on two consecutive passes: $2"
  else
    note "$1" "probe-failed" "probe failed once, reading again next pass: $2"
  fi
}

# CodeRabbit skips drafts and starts when the draft state ends. pr-merge.sh
# holds a merge for that start only with --wait, which the sweep does not pass,
# so the sweep holds it here. The hold also ends that many seconds after the
# first read that saw this draft end: a local clock behind GitHub's cannot
# stretch it.
coderabbit_start_hold() { # coderabbit_start_hold <pr> <since>
  local age held
  age=$(jq -rn --arg t "$2" 'now - ($t | fromdateiso8601) | floor' 2>/dev/null) || return 1
  held="${HELD[$1 $2]:-$SECONDS}"
  HELD["$1 $2"]="$held"
  [[ "$age" -lt "$CR_START_MAX" && $((SECONDS - held)) -lt "$CR_START_MAX" ]]
}

# pr-merge.sh prints several lines: the result first, then a hint or a
# command, and some results span two lines. The last line alone is that hint,
# so the whole output goes into the log and the attention file, as one line.
one_line() { tr -s '\n\t ' '   ' <<<"$1" | sed 's/^ //; s/ $//'; }

sweep_one() { # sweep_one <owner/repo#N>
  local pr="$1" repo num out rc state action why mout head unsettled since match=()
  repo="${pr%#*}"; num="${pr##*#}"

  rc=0
  out=$("$SCRIPT_DIR/pr-status.sh" -R "$repo" "$num" --json 2>"$ERR") || rc=$?
  if [ "$rc" -ne 0 ]; then
    probe_failed "$pr" "exit $rc: $(one_line "$(cat "$ERR")")"
    return
  fi
  if ! state=$(jq -er '.state' <<<"$out" 2>/dev/null) \
     || ! action=$(jq -er '.next.action' <<<"$out" 2>/dev/null); then
    probe_failed "$pr" "no .state/.next.action in the --json output"
    return
  fi
  why=$(jq -r '.next.why // ""' <<<"$out" 2>/dev/null) || why=""

  # Before the MERGED test: ALL MERGED must not cover another head.
  head=$(jq -r '.headOid // ""' <<<"$out" 2>/dev/null) || head=""
  if [[ -n "${REVIEWED[$pr]:-}" && "$head" != "${REVIEWED[$pr]}" ]]; then
    attention "$pr" "the head is ${head:-not in the pr-status.sh answer}, but the list names ${REVIEWED[$pr]} as reviewed (state $state, NEXT: $action); not merged by this sweep — review the head, put its SHA into the list, then start the sweep again"
    return
  fi
  if [[ -n "$head" ]]; then
    [[ -n "${HEAD[$pr]:-}" ]] || HEAD[$pr]="$head"
    if [[ "$head" != "${HEAD[$pr]}" ]]; then
      attention "$pr" "the head changed from ${HEAD[$pr]} to $head during the sweep (state $state, NEXT: $action); not merged by this sweep at the new head — review it, then start the sweep again"
      return
    fi
    match=(--match-head "${REVIEWED[$pr]:-$head}")
  fi

  if [ "$state" = "MERGED" ]; then
    FAILS[$pr]=0
    FINISHED[$pr]="merged"
    note "$pr" "merged" "MERGED"
    return
  fi

  # Only an explicit false waits: without the field, request-review stops. And
  # only for a commit the list names as reviewed: the approval that ends this
  # wait can come from a workflow that approves every head.
  unsettled=$(jq -r '.checks_settled == false' <<<"$out" 2>/dev/null) || unsettled=""

  if [[ "$action" == "request-review" && "$unsettled" == "true" && -n "${REVIEWED[$pr]:-}" ]]; then
    FAILS[$pr]=0
    note "$pr" "request-review, checks not settled" "waiting: the checks have not settled, NEXT: $action — $why"
    return
  fi

  case "$action" in
    rules-unavailable)
      probe_failed "$pr" "NEXT: $action — $why" ;;
    wait|await-review|await-checks|await-capacity)
      FAILS[$pr]=0
      note "$pr" "$action" "waiting: NEXT: $action — $why" ;;
    merge)
      FAILS[$pr]=0
      if [ -n "${ENQUEUED[$pr]:-}" ]; then
        attention "$pr" "NEXT: merge again after pr-merge.sh returned 0 — the entry probably left the merge queue; read the timeline before re-queuing ($why)"
        return
      fi
      since=$(jq -r '.coderabbit_due_since // ""' <<<"$out" 2>/dev/null) || since=""
      if coderabbit_start_hold "$pr" "$since"; then
        note "$pr" "coderabbit-start $since" "waiting: marked ready at $since and CodeRabbit has no result for this head yet; not merging in a pass less than ${CR_START_MAX}s after that time"
        return
      fi
      rc=0
      mout=$("$SCRIPT_DIR/pr-merge.sh" -R "$repo" "$num" ${match[@]+"${match[@]}"} 2>&1) || rc=$?
      case "$rc" in
        0) ENQUEUED[$pr]=1
           LAST[$pr]=""
           note "$pr" "merge-rc0" "pr-merge.sh rc=0: $(one_line "$mout")" ;;
        1) LAST[$pr]=""
           note "$pr" "merge-rc1" "pr-merge.sh rc=1 (gate shut, reading again next pass): $(one_line "$mout")" ;;
        *) attention "$pr" "pr-merge.sh rc=$rc: $(one_line "$mout")" ;;
      esac ;;
    *)
      FAILS[$pr]=0
      attention "$pr" "NEXT: $action — $why" ;;
  esac
}

start=$(date +%s)
deadline=$((start + TIMEOUT))
printf '%s sweep of %d PR(s), interval %ss, timeout %ss, attention file %s\n' \
  "$(ts)" "${#PRS[@]}" "$INTERVAL" "$TIMEOUT" "$ATTN"

while :; do
  for pr in "${PRS[@]}"; do
    [ -n "${FINISHED[$pr]:-}" ] && continue
    sweep_one "$pr"
  done

  if [ "$ATTENTION" = "1" ]; then
    printf '%s stopped: %s PR(s) need attention, listed in %s\n' \
      "$(ts)" "$(wc -l < "$ATTN" | tr -d ' ')" "$ATTN"
    exit 3
  fi

  open=0
  for pr in "${PRS[@]}"; do
    [ "${FINISHED[$pr]:-}" = "merged" ] || open=$((open + 1))
  done
  if [ "$open" -eq 0 ]; then
    echo "ALL MERGED"
    exit 0
  fi

  now=$(date +%s)
  if [ "$now" -ge "$deadline" ]; then
    printf '%s TIMEOUT after %ss with %d PR(s) open:\n' "$(ts)" "$((now - start))" "$open"
    for pr in "${PRS[@]}"; do
      [ "${FINISHED[$pr]:-}" = "merged" ] || printf '  %s last: %s\n' "$pr" "${LAST[$pr]:-not read}"
    done
    exit 4
  fi

  left=$((deadline - now))
  sleep "$(( INTERVAL < left ? INTERVAL : left ))"
done
