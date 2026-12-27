#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# Regression test: a replaced copy of pr-merge.sh runs the installed one.
#
# lufox-digital/ofelia#1082 was merged on 2026-12-26 through the cached 1.50.0,
# half an hour after 1.50.1 had replaced it. 1.50.1 reports architecture
# findings in a review body, 1.50.0 does not, so the finding on that pull
# request was missed.
#
# Runs in a plugin cache built in a temporary directory; needs no network.

set -uo pipefail

REAL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/skills/git-workflow/scripts/pr-merge.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CACHE="$TMP/plugins/cache/some-marketplace/git-workflow"

fail=0
check() { # check <name> <expected> <actual>
    local name="$1" want="$2" got="$3"
    if [[ "$want" == "$got" ]]; then
        echo "  ok   $name"
    else
        echo "  FAIL $name: expected '$want', got '$got'"
        fail=1
    fi
}

# old <version>: the script under test, marked as replaced.
# stub <version> [replaced]: a copy that prints its version and arguments.
old() {
    mkdir -p "$CACHE/$1/skills/git-workflow/scripts"
    cp "$REAL" "$CACHE/$1/skills/git-workflow/scripts/pr-merge.sh"
    echo 1798244999717 > "$CACHE/$1/.orphaned_at"
}
stub() {
    mkdir -p "$CACHE/$1/skills/git-workflow/scripts"
    {
        echo '#!/usr/bin/env bash'
        echo "printf 'ran $1'; printf ' [%s]' \"\$@\"; echo; exit 7"
    } > "$CACHE/$1/skills/git-workflow/scripts/pr-merge.sh"
    [[ "${2:-}" != replaced ]] || echo 1 > "$CACHE/$1/.orphaned_at"
}
call() { # call <version> <args...>
    local version="$1"; shift
    out="$(bash "$CACHE/$version/skills/git-workflow/scripts/pr-merge.sh" "$@" 2>"$TMP/err")"
    rc=$?
}
reset() { rm -rf "$CACHE"; }

echo "case 1: the installed copy gets every argument, its exit code comes back"
reset; old 1.50.0; stub 1.50.1
call 1.50.0 -R 'o/r x' 7 --a-flag-of-later
check "arguments" "ran 1.50.1 [-R] [o/r x] [7] [--a-flag-of-later]" "$out"
check "exit code" 7 "$rc"
check "stderr names both versions" 1 "$(grep -c 'version 1.50.0 was replaced; running the installed 1.50.1' "$TMP/err")"

echo "case 2: without arguments"
call 1.50.0
check "no argument appears" "ran 1.50.1 []" "$out"

echo "case 3: 1.10.0 is newer than 1.9.0, and a replaced version is passed over"
reset; old 1.8.0; stub 1.9.0; stub 1.10.0; stub 1.11.0 replaced
call 1.8.0 7
check "newest installed version" "ran 1.10.0 [7]" "$out"

echo "case 4: --version and --help answer for the copy that was called"
call 1.8.0 --version
check "--version does not hand over" 0 "$(grep -c '^ran' <<<"$out")"
check "--version exits 0" 0 "$rc"
call 1.8.0 --help
check "--help does not hand over" 0 "$(grep -c '^ran' <<<"$out")"
call 1.8.0 -h
check "-h does not hand over" 0 "$(grep -c '^ran' <<<"$out")"
call 1.8.0 -R --help -R o/r 7
check "--help as a value hands over" "ran 1.10.0 [-R] [--help] [-R] [o/r] [7]" "$out"
call 1.8.0 'https://github.com/o/r/pull/7?x= --version '
check "--version inside an argument hands over" "ran 1.10.0 [https://github.com/o/r/pull/7?x= --version ]" "$out"

echo "case 5: these copies run themselves (an unknown flag shows it)"
own() { # own <name> <version>
    call "$2" --no-such-flag
    check "$1" "pr-merge: unknown flag: --no-such-flag" "$(cat "$TMP/err")"
}
reset; old 1.50.0; rm "$CACHE/1.50.0/.orphaned_at"; stub 1.50.1
own "a copy without the mark" 1.50.0
reset; old 1.50.0; stub 1.49.0
own "only an older version is installed" 1.50.0
reset; old 1.50.0; mkdir -p "$CACHE/1.50.1" "$CACHE/unknown"
own "the newer version has no pr-merge.sh" 1.50.0

exit "$fail"
