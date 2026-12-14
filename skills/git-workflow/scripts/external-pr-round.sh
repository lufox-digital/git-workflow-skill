#!/usr/bin/env bash
# external-pr-round.sh — list the open pull requests of outside contributors
# in one or more organisations, and say for each whether it is new, changed
# since your last review, or unchanged.
#
# Why this exists: a recurring "review the external PRs again, new and old"
# round rebuilt three things by hand every time — the list of open PRs, the
# filter to outside authors, and which PR got a commit after the last review.
# A hand-written search stops at its limit without a warning (gh search prs
# fetches 30 results unless --limit says otherwise). This script does the
# three steps the same way every time and refuses to answer from a list it
# could not read in full.
#
# Usage:
#   external-pr-round.sh --org ORG [--org ORG ...] [--reviewer LOGIN]
#                        [--exclude LOGIN [--exclude LOGIN ...]] [--json]
#
#   --org        organisation to search; repeat for several
#   --reviewer   login whose review marker counts (default: the gh user);
#                logins are compared without regard to case
#   --exclude    author login to leave out even if outside; repeatable
#   --json       print a JSON array instead of the table
#
# Outside author: not a bot (user type Bot or a login ending in [bot]) and an
# author_association other than OWNER, MEMBER or COLLABORATOR. The association
# is what the API reports to YOUR token; a member with private membership is
# reported as MEMBER only to a token that can see the membership.
#
# Review marker: an issue comment or a review body by --reviewer (an inline
# comment on a line does not count) whose first line starts
# with "Reviewed at <sha>", "Review at <sha>" or "Own review <sha>" (7 to 40
# hex characters, optionally in backticks or as the text of a Markdown link;
# a link to .../commit/<40 hex> supplies the full SHA). The newest marker
# counts. A short SHA that prefixes the head is resolved through the API
# before the PR counts as unchanged: a crafted commit can share a 7-character
# prefix, and a short SHA that does not resolve to the head reads as changed.
# Status:
#   new        the reviewer has neither commented on nor reviewed the PR
#   changed    the marker names another commit than the current head
#   unmarked   the reviewer commented or reviewed, but no first line names a
#              commit, so the script cannot tell what was reviewed
#   unchanged  the marker names the current head
# "replies" counts comments and reviews by others than the reviewer and bots
# that are newer than the marker (for unmarked: newer than the reviewer's
# last comment or review), so an unchanged PR whose author answered the
# review still stands out.
#
# Archived repositories are left out (archived:false): their PRs cannot be
# reviewed or merged.
#
# Exit codes: 0 listed, 1 an API read failed, 2 usage error, 3 the search
# could not be read in full (more than 1000 hits, incomplete_results set by a
# timed-out search, two reads of the pages naming different PRs, or fewer
# distinct items than the total it reported) — no list is
# printed then, because a partial list reads like a complete one.

# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH

set -euo pipefail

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

die() { printf 'external-pr-round: %s\n' "$*" >&2; exit 2; }
fail_api() { printf 'external-pr-round: %s\n' "$*" >&2; exit 1; }

ORGS=()
EXCLUDE=()
REVIEWER=""
JSON=0
while [ $# -gt 0 ]; do
  case "$1" in
    --org)      [ $# -ge 2 ] || die "--org needs a value"; ORGS+=("$2"); shift 2 ;;
    --reviewer) [ $# -ge 2 ] || die "--reviewer needs a value"; REVIEWER="$2"; shift 2 ;;
    --exclude)  [ $# -ge 2 ] || die "--exclude needs a value"; EXCLUDE+=("$2"); shift 2 ;;
    --json)     JSON=1; shift ;;
    --version)  skill_version; exit 0 ;;
    -h|--help)  awk 'NR>1 && /^#/ {sub(/^# ?/,""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
    *)          die "unknown argument: $1" ;;
  esac
done
[ ${#ORGS[@]} -gt 0 ] || die "usage: external-pr-round.sh --org ORG [--org ORG ...] [--reviewer LOGIN] [--exclude LOGIN [--exclude LOGIN ...]] [--json]"
command -v jq >/dev/null || die "jq is required"

if [ -z "$REVIEWER" ]; then
  REVIEWER="$(gh api user --jq .login 2>/dev/null)" || fail_api "could not read the gh user; pass --reviewer"
  [ -n "$REVIEWER" ] || fail_api "the gh user has no login; pass --reviewer"
fi

excl_json="$(printf '%s\n' "${EXCLUDE[@]+"${EXCLUDE[@]}"}" | jq -R . | jq -sc 'map(select(. != "") | ascii_downcase)')"

# read_search ORG QUERY: every search page as one JSON array of items; exit 3
# when the search API reports a timed-out (incomplete) result.
read_search() {
  local org="$1" query="$2" pages
  pages="$(gh api -X GET search/issues -f q="$query" -f sort=created -f order=asc -f per_page=100 --paginate --jq '{incomplete: .incomplete_results, items}' 2>/dev/null | jq -sc .)" \
    || fail_api "search pages failed for $org"
  if [ "$(jq 'any(.[]; .incomplete == true)' <<<"$pages")" = "true" ]; then
    printf 'external-pr-round: the search for %s timed out (incomplete_results)\n' "$org" >&2
    exit 3
  fi
  jq -c '[.[].items[]]' <<<"$pages"
}

# Search every organisation. The search API returns at most 1000 hits per
# query, so a larger total is reported, not silently cut.
items="[]"
for org in "${ORGS[@]}"; do
  q="org:$org is:pr is:open archived:false"
  count="$(gh api -X GET search/issues -f q="$q" -f per_page=1 --jq '"\(.total_count) \(.incomplete_results)"' 2>/dev/null)" \
    || fail_api "search failed for $org"
  total="${count%% *}"
  # A timed-out count can report 0 hits, which would skip the page reads.
  if [ "${count#* }" = "true" ]; then
    printf 'external-pr-round: the search for %s timed out (incomplete_results)\n' "$org" >&2
    exit 3
  fi
  case "$total" in
    ''|*[!0-9]*) fail_api "search for $org returned no total" ;;
    *) ;;
  esac
  if [ "$total" -gt 1000 ]; then
    printf 'external-pr-round: %s has %s open PRs; the search API returns at most 1000\n' "$org" "$total" >&2
    exit 3
  fi
  # The pages are read twice, sorted by creation date, and must name the same
  # PRs: a PR that closes or opens between two page reads shifts the pages, so
  # one PR can be skipped while the count still matches.
  page_items="[]"
  if [ "$total" -gt 0 ]; then
    page_items="$(read_search "$org" "$q")" || exit $?
    again="$(read_search "$org" "$q")" || exit $?
    if [ "$(jq -c '[.[].id] | sort' <<<"$page_items")" != "$(jq -c '[.[].id] | sort' <<<"$again")" ]; then
      printf 'external-pr-round: the open PRs of %s changed while they were read\n' "$org" >&2
      exit 3
    fi
  fi
  got="$(jq '[.[].id] | unique | length' <<<"$page_items")"
  if [ "$got" -ne "$total" ]; then
    printf 'external-pr-round: %s reported %s open PRs but %s distinct ones were read\n' "$org" "$total" "$got" >&2
    exit 3
  fi
  # Bulk JSON reaches jq through /dev/fd, never as an argument: search items
  # carry PR bodies, and a large array exceeds the argument limit (E2BIG).
  items="$(jq -cs '.[0] + .[1]' <(printf '%s' "$items") <(printf '%s' "$page_items"))"
done

outside="$(jq -c --argjson ex "$excl_json" '
  [ .[]
    | select((.user.type // "") != "Bot")
    | select((.user.login // "") | endswith("[bot]") | not)
    | select(.author_association as $a | ["OWNER","MEMBER","COLLABORATOR"] | index($a) | not)
    | select((.user.login // "" | ascii_downcase) as $l | $ex | index($l) | not)
    | { repo: (.repository_url | sub("^.*/repos/"; "")), number, title,
        author: .user.login, association: .author_association } ]' <<<"$items")"

rows="[]"
n="$(jq length <<<"$outside")"
i=0
while [ "$i" -lt "$n" ]; do
  pr="$(jq -c ".[$i]" <<<"$outside")"
  repo="$(jq -r .repo <<<"$pr")"; num="$(jq -r .number <<<"$pr")"
  head="$(gh api "repos/$repo/pulls/$num" --jq .head.sha 2>/dev/null)" \
    || fail_api "could not read $repo#$num"
  ic="$(gh api --paginate "repos/$repo/issues/$num/comments?per_page=100" --jq '.[] | {login: .user.login, type: .user.type, at: .created_at, body}' 2>/dev/null | jq -sc .)" \
    || fail_api "could not read the comments of $repo#$num"
  rv="$(gh api --paginate "repos/$repo/pulls/$num/reviews?per_page=100" --jq '.[] | {login: .user.login, type: .user.type, at: .submitted_at, body}' 2>/dev/null | jq -sc .)" \
    || fail_api "could not read the reviews of $repo#$num"
  rc="$(gh api --paginate "repos/$repo/pulls/$num/comments?per_page=100" --jq '.[] | {login: .user.login, type: .user.type, at: .created_at, body: ""}' 2>/dev/null | jq -sc .)" \
    || fail_api "could not read the review comments of $repo#$num"
  row="$(jq -nc --argjson pr "$pr" --arg head "$head" --arg me "$(printf '%s' "$REVIEWER" | tr '[:upper:]' '[:lower:]')" \
          --slurpfile ic <(printf '%s' "$ic") --slurpfile rv <(printf '%s' "$rv") --slurpfile rc <(printf '%s' "$rc") '
    def marker: (.body // "") | split("\n")[0]
      | (capture("^(Reviewed at|Review at|Own review):? \\[?`?(?<sha>[0-9a-f]{7,40})\\b`?(\\]\\([^)]*/commit/(?<full>[0-9a-f]{40})\\b)?")? // {})
      | .sha as $s | if (.full != null and (.full | startswith($s // "-"))) then .full else $s end;
    ([$ic[0][], $rv[0][]] | map(select((.login // "" | ascii_downcase) == $me and .at != null))) as $mine
    | ($mine | map(. + {sha: marker}) | map(select(.sha != null)) | sort_by(.at) | last) as $m
    | ($mine | sort_by(.at) | last) as $last
    | ($m.sha // null) as $sha
    | (if $sha != null then (if ($head | startswith($sha)) then "unchanged" else "changed" end)
       elif $last != null then "unmarked"
       else "new" end) as $status
    | (($m // $last) | if . == null then null else .at end) as $since
    | ([$ic[0][], $rc[0][], $rv[0][]]
       | map(select((.login // "" | ascii_downcase) != $me and (.type // "") != "Bot" and ((.login // "") | endswith("[bot]") | not)))
       | map(select($since == null or .at > $since)) | length) as $replies
    | $pr + {head: $head[0:7], fullhead: $head, marker: ($sha // ""), reviewed: (($sha // "") | .[0:7]), status: $status,
             replies: (if $since == null then null else $replies end)}')"
  # A short marker that prefixes the head is checked against the full SHA the
  # API resolves it to; anything but the head (or a failed lookup) is changed.
  if [ "$(jq -r .status <<<"$row")" = "unchanged" ]; then
    marker="$(jq -r .marker <<<"$row")"
    if [ "${#marker}" -lt 40 ]; then
      full="$(gh api "repos/$repo/commits/$marker" --jq .sha 2>/dev/null)" || full=""
      [ "$full" = "$head" ] || row="$(jq -c '.status = "changed"' <<<"$row")"
    fi
  fi
  row="$(jq -c 'del(.fullhead, .marker)' <<<"$row")"
  rows="$(jq -c --argjson r "$row" '. + [$r]' <<<"$rows")"
  i=$((i + 1))
done

rows="$(jq -c 'sort_by((.status as $s | ["new","changed","unmarked","unchanged"] | index($s)), .repo, .number)' <<<"$rows")"

if [ "$JSON" -eq 1 ]; then
  jq . <<<"$rows"
  exit 0
fi

printf 'reviewer: %s · organisations: %s · outside PRs: %s\n' "$REVIEWER" "${ORGS[*]}" "$(jq length <<<"$rows")"
jq -r '.[] | [ .status, "\(.repo)#\(.number)", .head,
               (if .reviewed == "" then "-" else .reviewed end),
               (if .replies == null then "-" else "\(.replies) replies" end),
               .author, .title ] | map(tostring | gsub("[\u0001-\u001f\u007f-\u009f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]"; "?")) | @tsv' <<<"$rows" \
  | awk -F'\t' '{ printf "%-9s  %-45s  %-7s  %-7s  %-10s  %-20s  %s\n", $1, $2, $3, $4, $5, $6, $7 }'
