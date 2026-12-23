#!/usr/bin/env -S uv run --script
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
#
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""PreToolUse hook on REPL (Code Mode): refuse a hand-written loop that waits on a pull request.

validate_git_command.py refuses such a loop in a Bash command. In a REPL script
the loop is JavaScript, and Bash sees only the single calls inside it, so that
gate never fires. Observed on 2026-12-22: a loop read pr-status.sh every four
minutes and went on while the output matched /pending/. The finished pull
request printed "0 pending", so the loop ran for 59 minutes until it was
stopped by hand. pr-status.sh --watch returns at the first event that needs an
action.

Refused: a for, while, do or setInterval body that holds both a wait of at
least MIN_WAIT_SECONDS and a read of a pull request's state. These pass: a
shorter wait, the usual spacing of retries after an error; a `for (… of …)` loop,
which pauses between several pull requests; every loop that uses --watch; and
text in ordinary strings, for example a file the script writes. A quote or
bracket in a regular expression literal can hide a loop from this hook: it reads
no such literals. Measured on
177,315 stored REPL scripts, the first two are the shapes that are no wait for
one pull request.

Some waits are none that --watch can do, for example for a new head commit or
for another person's merge. A comment "// pr-poll-ok: <reason>" in the script
lets it pass.
"""

import json
import re
import sys
from pathlib import Path

POLLS_PR = re.compile(
    r"\bgh\s+pr\s+(?:view|checks|status)\b|\bgh\s+api\b[^\n]*?/pulls/|\bpr-status\.sh\b"
)
MIN_WAIT_SECONDS = 25
ALLOWED = re.compile(r"//[ \t]*pr-poll-ok:[ \t]*\S")
# pr-status.sh is not on PATH; name the copy that ships with this plugin.
PR_STATUS = (
    Path(__file__).resolve().parents[1] / "skills/git-workflow/scripts/pr-status.sh"
)
SHELL_WAITS = (
    re.compile(r"\btimeout\s+(\d+)\s+tail\s+-f\s+/dev/null\b"),
    re.compile(r"(?:^|[;&|\n]\s*)sleep\s+(\d+)"),
)
# The milliseconds, when they are a plain number; any other value counts as long.
JS_WAIT = re.compile(r"\bsleep\s*\((?:\s*([\d_.eE]+)\s*\))?")
FOR_OF = re.compile(r"for\s*(?:await\s*)?\([^;()]*\sof\s")
LOOP = re.compile(r"\b(?:for\s*(?:await\s*)?\(|while\s*\(|do\s*\{|setInterval\s*\()")
SCRIPT_CONST = re.compile(r"\b([A-Za-z_$][\w$]*)\s*=\s*\0(\d+)\0")
CLOSING = {"(": ")", "{": "}", "[": "]"}


def split_strings(code: str) -> tuple[str, list[tuple[bool, str]]]:
    """Return the code with each string replaced by a marker, and the strings.

    A string is stored with a flag that says whether the shell runs it: a
    template or argument of $. The marker is NUL, index, NUL.
    """
    out: list[str] = []
    strings: list[tuple[bool, str]] = []
    i, n = 0, len(code)
    while i < n:
        ch = code[i]
        if code.startswith("//", i):
            end = code.find("\n", i)
            i = n if end < 0 else end
        elif code.startswith("/*", i):
            end = code.find("*/", i + 2)
            i = n if end < 0 else end + 2
        elif ch in "'\"`":
            start = i + 1
            i = _string_end(code, i)
            strings.append((_after_dollar(out), code[start : i - 1]))
            out.append(f"\0{len(strings) - 1}\0")
        else:
            out.append(ch)
            i += 1
    return "".join(out), strings


def _after_dollar(out: list[str]) -> bool:
    """True when the code so far ends with $ or $(, whitespace aside."""
    end = len(out)
    while end and out[end - 1].isspace():
        end -= 1
    return "".join(out[max(0, end - 2) : end]).endswith(("$", "$("))


def _string_end(code: str, i: int) -> int:
    """The index after the string that starts at i, template values included."""
    quote, i, n = code[i], i + 1, len(code)
    while i < n:
        if code[i] == "\\":
            i += 2
        elif code[i] == quote:
            return i + 1
        elif quote == "`" and code.startswith("${", i):
            depth, i = 1, i + 2
            while i < n and depth:
                if code[i] in "'\"`":
                    i = _string_end(code, i)
                    continue
                depth += (code[i] == "{") - (code[i] == "}")
                i += 1
        else:
            i += 1
    return n


def _close(code: str, i: int) -> int:
    """The index after the bracket that closes the one at i."""
    opening, closing, depth = code[i], CLOSING[code[i]], 0
    while i < len(code):
        depth += (code[i] == opening) - (code[i] == closing)
        i += 1
        if not depth:
            break
    return i


def loop_spans(code: str) -> list[str]:
    """Each loop of the code: its head and its body."""
    spans = []
    for match in LOOP.finditer(code):
        end = _close(code, match.end() - 1)
        if match.group().startswith(("for", "while")):
            rest = code[end:]
            body = end + len(rest) - len(rest.lstrip())
            if code[body : body + 1] == "{":
                end = _close(code, body)
            else:
                stop = code.find(";", body)
                end = len(code) if stop < 0 else stop
        spans.append(code[match.start() : end])
    return spans


def _js_seconds(milliseconds: str) -> float:
    """The seconds of a number such as 5000, 5_000 or 9e4; anything else counts as long."""
    try:
        return float(milliseconds) / 1000
    except ValueError:
        return MIN_WAIT_SECONDS


def long_wait(span: str, shell: list[str]) -> bool:
    """True when the loop pauses for MIN_WAIT_SECONDS or longer."""
    waits = JS_WAIT.findall(span)
    if span.startswith("setInterval"):
        waits.append(span.rstrip("), \t\n").rpartition(",")[2].strip())
    js = [_js_seconds(ms) for ms in waits]
    sh = (int(s) for text in shell for wait in SHELL_WAITS for s in wait.findall(text))
    return any(seconds >= MIN_WAIT_SECONDS for seconds in (*js, *sh))


def waits_on_pr(code: str) -> bool:
    masked, strings = split_strings(code)
    names = {
        name
        for name, index in SCRIPT_CONST.findall(masked)
        if strings[int(index)][1].endswith("pr-status.sh")
    }
    for span in loop_spans(masked):
        if FOR_OF.match(span):
            continue
        shell = [
            strings[int(index)][1]
            for index in re.findall(r"\0(\d+)\0", span)
            if strings[int(index)][0]
        ]
        if any("--watch" in text for text in shell):
            continue
        polls = any(
            POLLS_PR.search(text)
            or any(
                re.search(r"\$\{\s*" + re.escape(name) + r"\s*\}", text)
                for name in names
            )
            for text in shell
        )
        if polls and long_wait(span, shell):
            return True
    return False


def main() -> None:
    try:
        payload = json.load(sys.stdin)
    except (ValueError, OSError):
        return
    if not isinstance(payload, dict) or payload.get("tool_name") != "REPL":
        return
    code = (payload.get("tool_input") or {}).get("code")
    if not isinstance(code, str) or ALLOWED.search(code) or not waits_on_pr(code):
        return
    pr_status = PR_STATUS if PR_STATUS.is_file() else "pr-status.sh"
    print(
        json.dumps(
            {
                "hookSpecificOutput": {
                    "hookEventName": "PreToolUse",
                    "permissionDecision": "deny",
                    "permissionDecisionReason": (
                        "This script waits on a pull request in a loop of its own. Such a "
                        "loop knows one outcome and sleeps through the others: one of them "
                        'took "0 pending" for a running check and waited 59 minutes on a '
                        "finished pull request. pr-status.sh --watch returns at the first "
                        "event that needs an action. One per pull request, all at once, each "
                        "result logged as it arrives:\n"
                        '  await Promise.all([["owner/repo", 1]].map(([r, n]) => '
                        f"$`{pr_status} -R ${{r}} ${{n}} --watch`"
                        ".timeout(3700000).nothrow().then(o => self.log(r, n, o.output))))\n"
                        "It waits up to an hour and then ends with exit 1 and a TIMEOUT line; "
                        "without .timeout() the REPL stops waiting after 10 minutes. In a "
                        "subagent repeat it with --max-wait 140 and .timeout(170000). "
                        "To merge several pull requests use pr-sweep.sh beside it. "
                        "If the script waits for something --watch does not know, such as "
                        "a new head commit, add the comment // pr-poll-ok: <reason>. "
                        "See git-workflow, references/merge-gate-watcher.md."
                    ),
                }
            }
        )
    )


if __name__ == "__main__":
    main()
