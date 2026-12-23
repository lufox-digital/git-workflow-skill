# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
"""Tests for deny_repl_pr_poll.py: a REPL script that waits on a pull request itself."""

import json
import subprocess
import sys
import unittest
from pathlib import Path

HOOK = Path(__file__).with_name("deny_repl_pr_poll.py")

# The script of 2026-12-22, verbatim: it waited 59 minutes on "0 pending".
REAL = json.loads(
    "\"const PS = '/home/cybot/.claude/plugins/cache/netresearch-claude-code-marketplace/git-workflow/1.49.0/skills/git-workflow/scripts/pr-status.sh';\\nlet last = '';\\nfor (let i = 0; i < 22; i++) {\\n  await $(`timeout 240 tail -f /dev/null`, 300000).nothrow();\\n  const o = (await $`${PS} -R lufox-digital/t3x-nr-be-email-confirm 1 2>/dev/null`.nothrow()).stdout;\\n  last = o;\\n  const pending = /pending|queued|in_progress|IN_PROGRESS|QUEUED|PENDING/.test(o);\\n  if (o.includes('091de8a') && !pending) break;\\n}\\nlast.slice(0, 3000)\""
)


def verdict(code, tool="REPL"):
    payload = {"tool_name": tool, "tool_input": {"code": code}}
    proc = subprocess.run(
        [sys.executable, str(HOOK)],
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        check=True,
    )
    if not proc.stdout.strip():
        return "pass"
    return json.loads(proc.stdout)["hookSpecificOutput"]["permissionDecision"]


class ReplPrPoll(unittest.TestCase):
    def test_the_real_script_is_denied(self):
        self.assertEqual("deny", verdict(REAL))

    def test_other_loops_with_a_wait_are_denied(self):
        for code in (
            "while (true) { const s = await $`gh pr view 1 --json state`.json(); if (s.state !== 'OPEN') break; await sleep(60000); }",
            "do { await sleep(9e4); o = await $`gh pr checks 1`.nothrow(); } while (/pending/.test(o.stdout))",
            "setInterval(async () => { log(await $`gh api repos/o/r/pulls/1`.json()); await sleep(delay); }, 60000)",
            "for (;;) { await $`sleep 60; pr-status.sh -R o/r 1`; }",
        ):
            self.assertEqual("deny", verdict(code), code)

    def test_a_loop_over_pull_requests_without_a_wait_passes(self):
        self.assertEqual(
            "pass",
            verdict(
                "for (let n = 1; n < 3; n++) { log(await $`pr-status.sh -R o/r ${n}`.text()); }"
            ),
        )

    def test_watch_passes(self):
        self.assertEqual(
            "pass",
            verdict(
                "for (let n = 1; n < 3; n++) { $`pr-status.sh -R o/r ${n} --watch`.then(log); await sleep(30000); }"
            ),
        )

    def test_a_wait_outside_the_loop_passes(self):
        self.assertEqual(
            "pass",
            verdict(
                "for (let n = 1; n < 3; n++) { await $`pr-status.sh -R o/r ${n}`; } await sleep(60000);"
            ),
        )

    def test_a_loop_that_waits_on_something_else_passes(self):
        self.assertEqual(
            "pass",
            verdict(
                "for (;;) { await sleep(50000); if ((await $`curl -s localhost:80`.nothrow()).exitCode === 0) break; } await $`gh pr view 1`;"
            ),
        )

    def test_a_script_that_only_writes_such_a_loop_passes(self):
        self.assertEqual(
            "pass",
            verdict(
                "for (let i = 0; i < 2; i++) { await sleep(60000); await write(f, 'while true; do gh pr view 1; sleep 60; done'); }"
            ),
        )

    def test_retries_after_an_error_pass(self):
        self.assertEqual(
            "pass",
            verdict(
                "for (let k = 0; k < 3; k++) { o = await $`pr-status.sh -R o/r 1`.nothrow(); if (o.exitCode !== 2) break; await sleep(4000); }"
            ),
        )

    def test_the_shortest_refused_wait_is_25_seconds(self):
        loop = "for (;;) { await $`gh pr view 1`; await sleep(%d); }"
        self.assertEqual("deny", verdict(loop % 25000))
        self.assertEqual("pass", verdict(loop % 24000))

    def test_a_short_wait_passes_in_every_number_form(self):
        for ms in ("5_000", "5e3", "5000.0"):
            code = f"for (;;) {{ await $`gh pr view 1`; await sleep({ms}); }}"
            self.assertEqual("pass", verdict(code), ms)

    def test_the_period_of_a_timer_is_a_wait(self):
        timer = "setInterval(async () => { log(await $`gh pr view 1`); }, %s)"
        self.assertEqual("deny", verdict(timer % "60000"))
        self.assertEqual("deny", verdict(timer % "PERIOD"))
        self.assertEqual("pass", verdict(timer % "5000"))

    def test_a_template_far_from_its_dollar_sign_is_a_command(self):
        self.assertEqual(
            "deny",
            verdict("for (;;) { await $\n      `gh pr view 1`; await sleep(30000); }"),
        )

    def test_a_loop_body_without_braces_is_denied(self):
        self.assertEqual(
            "deny",
            verdict(
                "while (open) open = await $`sleep 60; gh pr status`.text(); done();"
            ),
        )

    def test_the_message_keeps_the_wait_in_the_foreground(self):
        payload = json.dumps({"tool_name": "REPL", "tool_input": {"code": REAL}})
        out = subprocess.run(
            [sys.executable, str(HOOK)],
            input=payload,
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertIn("--watch`.timeout(3700000)", out.stdout)

    def test_a_pause_between_pull_requests_passes(self):
        self.assertEqual(
            "pass",
            verdict(
                "for (const [r, n] of olds) { log(await $`gh pr view ${n} -R ${r}`.text()); await sleep(30000); }"
            ),
        )

    def test_a_loop_over_pull_requests_with_an_existing_variable_passes(self):
        self.assertEqual(
            "pass",
            verdict(
                "let n; for (n of [1, 2]) { log(await $`gh pr view ${n}`.text()); await sleep(30000); }"
            ),
        )

    def test_a_wait_loop_inside_a_loop_over_pull_requests_is_denied(self):
        self.assertEqual(
            "deny",
            verdict(
                "for (const n of [1, 2]) { for (let i = 0; i < 9; i++) { o = await $`gh pr checks ${n}`.nothrow(); await $`timeout 60 tail -f /dev/null`.nothrow(); } }"
            ),
        )

    def test_a_named_reason_lets_a_wait_pass(self):
        loop = "for (let i = 0; i < 40; i++) { await sleep(30000); h = await $`gh pr view 1 --json headRefOid`.json(); }"
        self.assertEqual("deny", verdict(loop))
        self.assertEqual("deny", verdict("// pr-poll-ok:\n" + loop), "no reason given")
        self.assertEqual(
            "pass", verdict("// pr-poll-ok: waits for a new head commit\n" + loop)
        )

    def test_the_message_names_a_script_that_exists(self):
        payload = json.dumps({"tool_name": "REPL", "tool_input": {"code": REAL}})
        out = subprocess.run(
            [sys.executable, str(HOOK)],
            input=payload,
            capture_output=True,
            text=True,
            check=True,
        )
        reason = json.loads(out.stdout)["hookSpecificOutput"][
            "permissionDecisionReason"
        ]
        self.assertTrue(Path(reason.split("$`")[1].split(" -R")[0]).is_file(), reason)

    def test_the_parser_reads_comments_escapes_and_nested_templates(self):
        poll = "for (;;) { await $`gh pr view 1`; await sleep(60000); }"
        for before in (
            "// it's a comment\n",
            "/* don't */ ",
            r"const a = 'it\'s'; ",
            "const b = `x ${ok ? `it's` : ''} z`; ",
        ):
            self.assertEqual("deny", verdict(before + poll), before)
        self.assertEqual("pass", verdict("// " + poll))
        self.assertEqual("pass", verdict("/* " + poll + " */"))

    def test_broken_code_and_other_tools_pass(self):
        self.assertEqual("pass", verdict("for (;;) { await $`pr-status.sh"))
        self.assertEqual("pass", verdict(REAL, tool="Bash"))


if __name__ == "__main__":
    unittest.main()
