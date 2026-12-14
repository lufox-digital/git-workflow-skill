#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Tests external-pr-round.sh against a stubbed gh: the outside-author filter,
# the four statuses (new, changed, unmarked, unchanged), the marker forms
# (plain, Markdown link with a full SHA, backticks with a colon, review body),
# the API check of a short marker, the replies count, several organisations,
# control characters in titles, the refusal to print a list the search
# could not read in full, and discussions too large for a command argument.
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
# search/issues is keyed on the org: qualifier: search_<org>.json.
path=""; expr="."; org=""; first=0
while [ $# -gt 0 ]; do
  case "$1" in
    api|--paginate) shift ;;
    -X) shift 2 ;;
    -f) case "$2" in
          q=*) org="${2#q=org:}"; org="${org%% *}" ;;
          per_page=1) first=1 ;;
        esac; shift 2 ;;
    --jq) expr="$2"; shift 2 ;;
    *) path="$1"; shift ;;
  esac
done
path="${path%%\?*}"
if [ "$path" = "search/issues" ]; then
  f="$GH_DATA/search_$org.json"
  [ -f "$f" ] || { echo "stub: no search data for $org" >&2; exit 1; }
  if [ "$first" -eq 1 ]; then jq -r -c "$expr" "$f"; exit 0; fi
  # search_<org>.2.json, when present, answers every second page read.
  if [ -f "$GH_DATA/search_$org.2.json" ]; then
    n=$(( $(cat "$GH_DATA/reads_$org" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$GH_DATA/reads_$org"
    [ $(( n % 2 )) -eq 0 ] && f="$GH_DATA/search_$org.2.json"
  fi
  jq -c "del(.total_count)" "$f" | jq -r -c "$expr"
  exit 0
fi
f="$GH_DATA/$(printf '%s' "$path" | tr '/' '_').json"
[ -f "$f" ] || { echo "stub: no data for $path" >&2; exit 1; }
jq -r -c "$expr" "$f"
STUB
chmod +x "$STUB_DIR/gh"

item() { # item <repo> <number> <login> <type> <association> [title]
  jq -nc --arg r "$1" --argjson n "$2" --arg l "$3" --arg t "$4" --arg a "$5" --arg title "${6:-t$2}" \
    '{id: ($r + "#" + ($n | tostring)), repository_url: ("https://api.github.com/repos/" + $r), number: $n, title: $title,
      user: {login: $l, type: $t}, author_association: $a}'
}
search() { # search <org> <total> <incomplete> <item>...
  local org="$1" total="$2" inc="$3"; shift 3
  printf '%s\n' "$@" | jq -sc --argjson t "$total" --argjson i "$inc" \
    '{total_count: $t, incomplete_results: $i, items: map(select(. != null))}' > "$D/search_$org.json"
}
search o 8 false \
  "$(item o/a 1 ext1 User CONTRIBUTOR)" \
  "$(item o/a 2 ext2 User NONE)" \
  "$(item o/b 3 ext3 User FIRST_TIME_CONTRIBUTOR)" \
  "$(item o/b 4 ext4 User CONTRIBUTOR)" \
  "$(item o/b 5 'helper[bot]' User NONE)" \
  "$(item o/b 6 member User MEMBER)" \
  "$(item o/b 7 skipme User CONTRIBUTOR)" \
  "$(item o/b 8 ghost Bot CONTRIBUTOR)"
search p 3 false \
  "$(item p/c 9 ext9 User NONE)" \
  "$(item p/c 10 ext10 User NONE "$(printf 'evil\033[2Jtitle')")" \
  "$(item p/c 11 ext11 User NONE)"
search over 1001 false
search short 9 false "$(item o/a 1 ext1 User CONTRIBUTOR)"
search inc 1 true "$(item o/a 1 ext1 User CONTRIBUTOR)"
search zinc 0 true
# bigbody: a member PR whose search item carries a 200 kB body; bigtalk: an
# outside PR with a 200 kB comment. Built from files, because a 200 kB
# argument exceeds the argument limit in the test as well.
head -c 200000 /dev/zero | tr '\0' x > "$STUB_DIR/big.txt"
jq -nc --rawfile b "$STUB_DIR/big.txt" '{total_count: 1, incomplete_results: false, items: [{id: "s/m#1",
  repository_url: "https://api.github.com/repos/s/m", number: 1, title: "t1", body: $b,
  user: {login: "member", type: "User"}, author_association: "MEMBER"}]}' > "$D/search_bigbody.json"
search bigtalk 1 false "$(item s/t 1 ext1 User NONE)"
search broken 1 false "$(item q/z 1 ext1 User NONE)"
# drift: the second read of the pages names another PR, same count
search drift 1 false "$(item o/a 1 ext1 User CONTRIBUTOR)"
cp "$D/search_drift.json" "$D/search_drift.1.json"
search drift 1 false "$(item o/a 2 ext2 User NONE)"
mv "$D/search_drift.json" "$D/search_drift.2.json"; mv "$D/search_drift.1.json" "$D/search_drift.json"
# dup: the pages repeat one PR, so the item count matches a total of 2
search dup 2 false "$(item o/a 1 ext1 User CONTRIBUTOR)" "$(item o/a 1 ext1 User CONTRIBUTOR)"
# edge: a null comment user, a backticked link marker, a bidi override in the title
search edge 1 false "$(item r/e 1 ext1 User NONE "$(printf 'a\u202eb')")"
printf '{"login":"me"}\n' > "$D/user.json"

pr() { # pr <repo> <number> <head> <issue-comments> <reviews> <review-comments>
  local base; base="$D/repos_$(printf '%s' "$1" | tr '/' '_')"
  printf '{"head":{"sha":"%s"}}\n' "$3" > "${base}_pulls_$2.json"
  printf '%s\n' "$4" > "${base}_issues_$2_comments.json"
  printf '%s\n' "$5" > "${base}_pulls_$2_reviews.json"
  printf '%s\n' "$6" > "${base}_pulls_$2_comments.json"
}
commit() { # commit <repo> <short> <full>: what repos/<repo>/commits/<short> resolves to
  printf '{"sha":"%s"}\n' "$3" > "$D/repos_$(printf '%s' "$1" | tr '/' '_')_commits_$2.json"
}
c() { # c <login> <type> <at> <body>
  jq -nc --arg l "$1" --arg t "$2" --arg at "$3" --arg b "$4" \
    '{user: {login: $l, type: $t}, created_at: $at, submitted_at: $at, body: $b}'
}
H2=aaaaaaa1234567890123456789012345678901ab
# 1: a marker by someone else does not count -> new
pr o/a 1 1111111aaaa "[$(c other User 2026-01-01T00:00:00Z 'Reviewed at 1111111')]" '[]' '[]'
# 2: Markdown link with the full head SHA; one author reply and one review by
#    the author after it, one bot comment after it (not counted), one author
#    comment before it -> unchanged without an API lookup, 2 replies
pr o/a 2 "$H2" "[$(c ext2 User 2026-01-01T00:00:00Z 'before'),$(c me User 2026-01-02T00:00:00Z "$(printf 'Reviewed at [aaaaaaa](https://x/o/a/commit/%s).\n\nbody' "$H2")"),$(c 'coderabbitai[bot]' Bot 2026-01-03T00:00:00Z 'bot'),$(c ext2 User 2026-01-04T00:00:00Z 'fixed')]" \
  "[$(c ext2 User 2026-01-05T00:00:00Z 'self')]" '[]'
# 3: marker in a review body names an older commit; a newer plain review of
#    mine without a marker does not replace it -> changed, 1 review-comment reply
pr o/b 3 ccccccc9999 '[]' "[$(c me User 2026-01-02T00:00:00Z 'Own review bbbbbbb'),$(c me User 2026-01-05T00:00:00Z 'Thanks')]" "[$(c ext3 User 2026-01-03T00:00:00Z '')]"
# 4: my comment without a marker -> unmarked, replies counted after it
pr o/b 4 ddddddd0000 "[$(c me User 2026-01-02T00:00:00Z 'Thanks, looks good'),$(c ext4 User 2026-01-03T00:00:00Z 'ok')]" '[]' '[]'
# shellcheck disable=SC2016 # the backticks are marker text, not a substitution
# 9: "Review at" + backticks + colon, short SHA that the API resolves to the head -> unchanged
pr p/c 9 9999999fffffffffffffffffffffffffffffffff '[]' "[$(c me User 2026-01-02T00:00:00Z 'Review at `9999999`: changes requested.')]" '[]'
commit p/c 9999999 9999999fffffffffffffffffffffffffffffffff
# 10: short marker prefixes the head, but the API resolves it to another commit
#     (a crafted prefix collision) -> changed
pr p/c 10 eeeeeee0000000000000000000000000000000aa "[$(c me User 2026-01-02T00:00:00Z 'Reviewed at eeeeeee.')]" '[]' '[]'
commit p/c eeeeeee eeeeeee1111111111111111111111111111111bb
# 11: short marker prefixes the head and the lookup fails -> changed
pr p/c 11 abcdef0000000000000000000000000000000000 "[$(c me User 2026-01-02T00:00:00Z 'Reviewed at abcdef0.')]" '[]' '[]'

# edge 1: a backticked SHA as link text, then a comment by a deleted user (user: null)
HE=1234567890abcdef1234567890abcdef12345678
MK="Reviewed at [\`1234567\`](https://x/r/e/commit/$HE)."
pr r/e 1 "$HE" "[$(c me User 2026-01-02T00:00:00Z "$MK"),{\"user\":null,\"created_at\":\"2026-01-03T00:00:00Z\",\"body\":\"x\"}]" '[]' '[]'
# 5-8: left out by the filters; their data exists so a broken filter shows
#    up as a wrong list, not as a missing stub file
for n in 5 6 7 8; do pr o/b "$n" "eeeeeee000$n" '[]' '[]' '[]'; done
# broken: comments exist, the PR itself cannot be read -> exit 1
pr q/z 1 unused '[]' '[]' '[]'
rm "$D/repos_q_z_pulls_1.json"
pr s/t 1 ccccccc1234 '[]' '[]' '[]'
jq -nc --rawfile b "$STUB_DIR/big.txt" '[{user: {login: "other", type: "User"}, created_at: "2026-01-01T00:00:00Z", body: $b}]' \
  > "$D/repos_s_t_issues_1_comments.json"

run() { PATH="$STUB_DIR:$PATH" GH_DATA="$D" "$SCRIPT" "$@"; }
st() { jq -r --arg r "$2" --argjson n "$3" '.[] | select(.repo == $r and .number == $n) | '"$4" <<<"$1"; }

echo "external-pr-round.sh"
out="$(run --org o --exclude skipme --json)"
check_eq "only outside, non-bot, non-excluded authors" "o/a#1 o/a#2 o/b#3 o/b#4" \
  "$(jq -r '[.[] | "\(.repo)#\(.number)"] | sort | join(" ")' <<<"$out")"
check_eq "no marker of mine -> new" "new" "$(st "$out" o/a 1 .status)"
check_eq "new has no replies count" "null" "$(st "$out" o/a 1 .replies)"
check_eq "linked full SHA on the head -> unchanged" "unchanged" "$(st "$out" o/a 2 .status)"
check_eq "replies after the marker count reviews too, bots left out" "2" "$(st "$out" o/a 2 .replies)"
check_eq "review-body marker on an older commit -> changed" "changed" "$(st "$out" o/b 3 .status)"
check_eq "changed shows the reviewed commit" "bbbbbbb" "$(st "$out" o/b 3 .reviewed)"
check_eq "review comments count as replies" "1" "$(st "$out" o/b 3 .replies)"
check_eq "comment without a marker -> unmarked" "unmarked" "$(st "$out" o/b 4 .status)"
check_eq "unmarked counts replies after my last comment" "1" "$(st "$out" o/b 4 .replies)"
check_eq "sorted new, changed, unmarked, unchanged" "new changed unmarked unchanged" "$(jq -r 'map(.status) | join(" ")' <<<"$out")"

out2="$(run --org o --org p --exclude skipme --json)"
check_eq "two organisations are both searched" "7" "$(jq length <<<"$out2")"
check_eq "backticked short marker resolved to the head -> unchanged" "unchanged" "$(st "$out2" p/c 9 .status)"
check_eq "short marker resolving to another commit -> changed" "changed" "$(st "$out2" p/c 10 .status)"
check_eq "short marker whose lookup fails -> changed" "changed" "$(st "$out2" p/c 11 .status)"

table="$(run --org o --org p --exclude skipme)"
check_eq "table header names reviewer and count" "reviewer: me · organisations: o p · outside PRs: 7" "$(head -1 <<<"$table")"
check_eq "table has one row per PR" "8" "$(wc -l <<<"$table" | tr -d ' ')"
if printf '%s' "$table" | LC_ALL=C grep -q "$(printf '\033')"; then bad "control characters in a title reach the terminal"; else ok "control characters in a title are replaced"; fi

rc=0; err="$(run --org over 2>&1 >/dev/null)" || rc=$?
check_eq "more than 1000 hits -> exit 3" "3" "$rc"
case "$err" in *"at most 1000"*) ok "over-limit message" ;; *) bad "over-limit message: $err" ;; esac

rc=0; stdout="$(run --org short 2>/dev/null)" || rc=$?
check_eq "fewer items than the total -> exit 3" "3" "$rc"
check_eq "no partial list printed" "" "$stdout"

rc=0; stdout="$(run --org inc 2>/dev/null)" || rc=$?
check_eq "incomplete_results -> exit 3" "3" "$rc"
check_eq "no list printed for an incomplete search" "" "$stdout"

rc=0; stdout="$(run --org broken 2>/dev/null)" || rc=$?
check_eq "a failed API read -> exit 1" "1" "$rc"
check_eq "no list printed after a failed read" "" "$stdout"

rc=0; stdout="$(run --org drift 2>/dev/null)" || rc=$?
check_eq "pages that change between two reads -> exit 3" "3" "$rc"
check_eq "no list printed for drifting pages" "" "$stdout"

rc=0; stdout="$(run --org dup 2>/dev/null)" || rc=$?
check_eq "a PR repeated across pages -> exit 3" "3" "$rc"
check_eq "no list printed for repeated PRs" "" "$stdout"

rc=0; edge="$(run --org edge --json)" || rc=$?
check_eq "a comment by a null user does not stop the run" "0" "$rc"
check_eq "backticked SHA as link text -> unchanged" "unchanged" "$(st "$edge" r/e 1 .status)"
edget="$(run --org edge)"
if printf '%s' "$edget" | grep -q "$(printf '\u202e')"; then bad "a bidi override in a title reaches the terminal"; else ok "a bidi override in a title is replaced"; fi

out3="$(run --org o --reviewer ME --exclude SKIPME --json)"
check_eq "--reviewer and --exclude ignore case" "o/a#1 o/a#2 o/b#3 o/b#4 unchanged" \
  "$(jq -r '([.[] | "\(.repo)#\(.number)"] | sort | join(" ")) + " " + ([.[] | select(.number == 2) | .status][0])' <<<"$out3")"

rc=0; stdout="$(run --org zinc 2>/dev/null)" || rc=$?
check_eq "incomplete_results on a count of 0 -> exit 3" "3" "$rc"
check_eq "no empty list printed for a timed-out count" "" "$stdout"

rc=0; big="$(run --org bigbody --org o --exclude skipme --json 2>/dev/null)" || rc=$?
check_eq "a 200 kB search item does not stop the run" "0 4" "$rc $(jq length <<<"$big" 2>/dev/null)"
rc=0; big="$(run --org bigtalk --json 2>/dev/null)" || rc=$?
check_eq "a 200 kB comment does not stop the run" "0 new" "$rc $(st "$big" s/t 1 .status 2>/dev/null)"

rc=0; run 2>/dev/null || rc=$?
check_eq "missing --org -> exit 2" "2" "$rc"

exit "$fail"
