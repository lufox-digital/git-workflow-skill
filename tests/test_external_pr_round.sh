#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Tests external-pr-round.sh against a stubbed gh: the outside-author filter,
# the four statuses (new, changed, unmarked, unchanged), the marker forms
# (plain, Markdown link, review body), the replies count, and the refusal to
# print a list the search could not read in full.
#
# Runs without network: gh is a stub that answers each API path from a file
# and applies the --jq filter with the real jq.

set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/external-pr-round.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT
D="$STUB_DIR/data"
mkdir -p "$D"

fail=0
ok()   { echo "  ok   $1"; }
bad()  { echo "  FAIL $1"; fail=1; }
check_eq() { # check_eq <label> <expected> <actual>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected '$2', got '$3'"; fi
}

cat > "$STUB_DIR/gh" <<'STUB'
#!/usr/bin/env bash
# Answers "gh api [flags] PATH [--jq EXPR]" from $GH_DATA/<PATH with / as _>.json.
path=""; expr="."; q=""
while [ $# -gt 0 ]; do
  case "$1" in
    api|--paginate) shift ;;
    -X) shift 2 ;;
    -f) case "$2" in per_page=1) q="total" ;; esac; shift 2 ;;
    --jq) expr="$2"; shift 2 ;;
    *) path="$1"; shift ;;
  esac
done
path="${path%%\?*}"
if [ "$path" = "search/issues" ] && [ "$q" = "total" ]; then
  printf '%s\n' "${GH_TOTAL:-$(jq '.items | length' "$GH_DATA/search_issues.json")}"
  exit 0
fi
f="$GH_DATA/$(printf '%s' "$path" | tr '/' '_').json"
[ -f "$f" ] || { echo "stub: no data for $path" >&2; exit 1; }
jq -r -c "$expr" "$f"
STUB
chmod +x "$STUB_DIR/gh"

item() { # item <repo> <number> <login> <type> <association>
  printf '{"repository_url":"https://api.github.com/repos/%s","number":%s,"title":"t%s","user":{"login":"%s","type":"%s"},"author_association":"%s"}' \
    "$1" "$2" "$2" "$3" "$4" "$5"
}
{
  printf '{"items":['
  item o/a 1 ext1 User CONTRIBUTOR; printf ','
  item o/a 2 ext2 User NONE; printf ','
  item o/b 3 ext3 User FIRST_TIME_CONTRIBUTOR; printf ','
  item o/b 4 ext4 User CONTRIBUTOR; printf ','
  item o/b 5 'helper[bot]' User NONE; printf ','
  item o/b 6 member User MEMBER; printf ','
  item o/b 7 skipme User CONTRIBUTOR; printf ','
  item o/b 8 ghost Bot CONTRIBUTOR
  printf ']}\n'
} > "$D/search_issues.json"
printf '{"login":"me"}\n' > "$D/user.json"

pr() { # pr <repo> <number> <head> <issue-comments> <reviews> <review-comments>
  local base; base="$D/repos_$(printf '%s' "$1" | tr '/' '_')"
  printf '{"head":{"sha":"%s"}}\n' "$3" > "${base}_pulls_$2.json"
  printf '%s\n' "$4" > "${base}_issues_$2_comments.json"
  printf '%s\n' "$5" > "${base}_pulls_$2_reviews.json"
  printf '%s\n' "$6" > "${base}_pulls_$2_comments.json"
}
c() { # c <login> <type> <at> <body>
  printf '{"user":{"login":"%s","type":"%s"},"created_at":"%s","submitted_at":"%s","body":"%s"}' "$1" "$2" "$3" "$3" "$4"
}
# 1: a marker by someone else does not count -> new
pr o/a 1 1111111aaaa "[$(c other User 2026-01-01T00:00:00Z 'Reviewed at 1111111')]" '[]' '[]'
# 2: Markdown-link marker on the head; one author reply after it, one bot
#    comment after it (not counted), one author comment before it -> unchanged, 1 reply
pr o/a 2 aaaaaaa1234 "[$(c ext2 User 2026-01-01T00:00:00Z 'before'),$(c me User 2026-01-02T00:00:00Z 'Reviewed at [aaaaaaa](https://x/commit/aaaaaaa).\\n\\nbody'),$(c 'coderabbitai[bot]' Bot 2026-01-03T00:00:00Z 'bot'),$(c ext2 User 2026-01-04T00:00:00Z 'fixed')]" '[]' '[]'
# 3: marker in a review body names an older commit; a newer plain review of
#    mine without a marker does not replace it -> changed, 1 review-comment reply
pr o/b 3 ccccccc9999 '[]' "[$(c me User 2026-01-02T00:00:00Z 'Own review bbbbbbb'),$(c me User 2026-01-05T00:00:00Z 'Thanks')]" "[$(c ext3 User 2026-01-03T00:00:00Z '')]"
# 4: my comment without a marker -> unmarked, replies counted after it
pr o/b 4 ddddddd0000 "[$(c me User 2026-01-02T00:00:00Z 'Thanks, looks good'),$(c ext4 User 2026-01-03T00:00:00Z 'ok')]" '[]' '[]'
# 5-8: left out by the filters; their data exists so a broken filter shows
#    up as a wrong list, not as a missing stub file
for n in 5 6 7 8; do pr o/b "$n" eeeeeee000$n '[]' '[]' '[]'; done

run() { PATH="$STUB_DIR:$PATH" GH_DATA="$D" "$SCRIPT" "$@"; }

echo "external-pr-round.sh"
out="$(run --org o --exclude skipme --json)"
check_eq "only outside, non-bot, non-excluded authors" "o/a#1 o/a#2 o/b#3 o/b#4" \
  "$(jq -r '[.[] | "\(.repo)#\(.number)"] | sort | join(" ")' <<<"$out")"
check_eq "no marker of mine -> new" "new" "$(jq -r '.[] | select(.number==1) | .status' <<<"$out")"
check_eq "new has no replies count" "null" "$(jq -r '.[] | select(.number==1) | .replies' <<<"$out")"
check_eq "linked marker on the head -> unchanged" "unchanged" "$(jq -r '.[] | select(.number==2) | .status' <<<"$out")"
check_eq "replies after the marker, bots left out" "1" "$(jq -r '.[] | select(.number==2) | .replies' <<<"$out")"
check_eq "review-body marker on an older commit -> changed" "changed" "$(jq -r '.[] | select(.number==3) | .status' <<<"$out")"
check_eq "changed shows the reviewed commit" "bbbbbbb" "$(jq -r '.[] | select(.number==3) | .reviewed' <<<"$out")"
check_eq "review comments count as replies" "1" "$(jq -r '.[] | select(.number==3) | .replies' <<<"$out")"
check_eq "comment without a marker -> unmarked" "unmarked" "$(jq -r '.[] | select(.number==4) | .status' <<<"$out")"
check_eq "unmarked counts replies after my last comment" "1" "$(jq -r '.[] | select(.number==4) | .replies' <<<"$out")"
check_eq "sorted new, changed, unmarked, unchanged" "new changed unmarked unchanged" "$(jq -r 'map(.status) | join(" ")' <<<"$out")"

table="$(run --org o --exclude skipme)"
check_eq "table header names reviewer and count" "reviewer: me · organisations: o · outside PRs: 4" "$(head -1 <<<"$table")"
check_eq "table has one row per PR" "5" "$(wc -l <<<"$table" | tr -d ' ')"

rc=0; err="$(GH_TOTAL=1001 run --org o 2>&1 >/dev/null)" || rc=$?
check_eq "more than 1000 hits -> exit 3" "3" "$rc"
case "$err" in *"at most 1000"*) ok "over-limit message" ;; *) bad "over-limit message: $err" ;; esac

rc=0; stdout="$(GH_TOTAL=9 run --org o 2>/dev/null)" || rc=$?
check_eq "fewer items than the total -> exit 3" "3" "$rc"
check_eq "no partial list printed" "" "$stdout"

rc=0; run 2>/dev/null || rc=$?
check_eq "missing --org -> exit 2" "2" "$rc"

exit "$fail"
