#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
# A merge-queue entry whose merge_group runs never get a runner. Observed on
# lufox-digital/jira-skill#358 (2026-12-10): enqueued 12:33:28Z, six
# merge_group runs of queue commit 6955c0ff created at 12:33:47-48Z sat in
# status "queued" while the organisation's runners were busy elsewhere, and
# pr-status.sh answered "wait ... ~25 min to go", GitHub's ETA. Read at
# 14:47Z, five had completed green and Security was still "queued"; the
# second case below is built from those rows.
#
# NEXT names await-capacity when the entry is AWAITING_CHECKS and older than
# --stuck-after, the runs were read in full, at least one is "queued", every
# unfinished run is "queued" (none in_progress or in another state), and the
# youngest queued run was created or re-run at least --stuck-after minutes ago,
# and every finished run is green. The why
# carries no ETA, and neither does the "in queue" line of the text report.
# Every other shape keeps its existing answer.
#
# Runs against a stubbed gh, so it needs no network and no repository.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/skills/git-workflow/scripts/pr-status.sh"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "$STUB_DIR"' EXIT

fail=0
QHEAD="6955c0ffc530509097d687e668b5f7fe0afbe393"

cat > "$STUB_DIR/gh" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in
    repos/*/rules/branches/*) echo '[]'; exit 0 ;;
    repos/*/actions/runs\?event=merge_group*)
      echo "\$*" >> "$STUB_DIR/runs-called"
      cat "$STUB_DIR/runs.json"; exit 0 ;;
  esac
done
cat "$STUB_DIR/graphql.json"
STUB
chmod +x "$STUB_DIR/gh"

# fixture <enqueued N min ago> <runs spec>
# runs spec: comma-separated name:status:conclusion:N-min-ago, where N sets
# created_at, run_started_at and updated_at alike (a queued run carries the
# same value in all three, as the live rows of jira-skill#358 do).
# The entry carries an ETA of 1500 s (25 min), so its absence is a finding.
fixture() {
  local enqueued_min=$1 runs_spec=$2
  rm -f "$STUB_DIR/runs-called"
  python3 - "$STUB_DIR" "$enqueued_min" "$runs_spec" "$QHEAD" <<'PY'
import sys, json, datetime
d, enq, spec, qhead = sys.argv[1:5]
now = datetime.datetime.now(datetime.timezone.utc)
ago = lambda m: (now - datetime.timedelta(minutes=int(m))).strftime("%Y-%m-%dT%H:%M:%SZ")
runs = []
for r in spec.split(","):
    name, status, concl, when = r.split(":")
    runs.append({"name": name, "status": status,
                 "conclusion": None if concl == "-" else concl,
                 "head_sha": qhead, "event": "merge_group",
                 "head_branch": "gh-readonly-queue/main/pr-358-eb782162c28439cf0959536152a1d3484eae8567",
                 "created_at": ago(when), "run_started_at": ago(when), "updated_at": ago(when)})
json.dump({"total_count": len(runs), "workflow_runs": runs}, open(d + "/runs.json", "w"))
head = "deadbeefcafe"
json.dump({"data": {"viewer": {"login": "someone"}, "repository": {
    "nameWithOwner": "o/r",
    "mergeCommitAllowed": True, "rebaseMergeAllowed": False, "squashMergeAllowed": False,
    "autoMergeAllowed": True,
    "pullRequest": {
        "id": "PR_kwTEST358", "number": 358, "title": "t", "state": "OPEN", "isDraft": False,
        "mergeQueue": {"id": "MQ_x"},
        "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "reviewDecision": "APPROVED",
        "mergeQueueEntry": {"state": "AWAITING_CHECKS", "position": 1, "estimatedTimeToMerge": 1500,
                            "enqueuedAt": ago(enq), "headCommit": {"oid": qhead}},
        "author": {"login": "someone", "__typename": "User"},
        "baseRefName": "main", "headRefName": "f", "headRefOid": head,
        "isCrossRepository": False,
        "comments": {"nodes": []},
        "reviews": {"nodes": [{"author": {"login": "reviewer"}, "state": "APPROVED",
                               "commit": {"oid": head}, "body": ""}]},
        "reviewRequests": {"nodes": []},
        "reviewThreads": {"nodes": []},
        "commits": {"nodes": [{"commit": {"oid": head, "statusCheckRollup": {
            "state": "SUCCESS", "contexts": {"pageInfo": {"hasNextPage": False}, "nodes": [
                {"__typename": "CheckRun", "name": "CI", "conclusion": "SUCCESS",
                 "status": "COMPLETED", "detailsUrl": "u",
                 "startedAt": "2026-01-01T00:00:00Z"}]}}}}]},
        "allCommits": {"nodes": [{"commit": {"oid": head, "signature": {"isValid": True}}}]},
    }}}}, open(d + "/graphql.json", "w"))
PY
}

status() { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 358 --json "$@"; }
text()   { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 358; }
watch()  { PATH="$STUB_DIR:$PATH" bash "$SCRIPT" -R o/r 358 --watch --interval 1 "$@"; }

check() {
  local label=$1 want=$2 got=$3
  if [[ "$got" == "$want" ]]; then echo "  ok   $label"
  else echo "  FAIL $label: got '$got', expected '$want'"; fail=1; fi
}
check_contains() {
  local label=$1 needle=$2 haystack=$3
  if [[ "$haystack" == *"$needle"* ]]; then echo "  ok   $label"
  else echo "  FAIL $label: '$needle' not in output:"; printf '%s\n' "$haystack" | sed 's/^/       /'; fail=1; fi
}
check_absent() {
  local label=$1 needle=$2 haystack=$3
  if [[ "$haystack" != *"$needle"* ]]; then echo "  ok   $label"
  else echo "  FAIL $label: '$needle' unexpectedly in output"; fail=1; fi
}
runs_called() { [[ -f "$STUB_DIR/runs-called" ]] && echo yes || echo no; }
next_action() { status "$@" | jq -r '.next.action'; }

CAP='await-capacity'
ETA='min to go'
IS_WAIT='NEXT is wait'
SIX="Lint:queued:-:75,CI:queued:-:75,Harness Verification:queued:-:75,Eval Validation:queued:-:75,Template Drift:queued:-:75,Security:queued:-:75"

echo "pr-status.sh: merge-queue entry whose queue runs never get a runner"

echo "case: all six queue runs queued for 75 min -> await-capacity, no ETA"
fixture 75 "$SIX"
out=$(status)
why=$(jq -r '.next.why' <<<"$out")
check          "NEXT is await-capacity" "$CAP" "$(jq -r '.next.action' <<<"$out")"
check_contains "the why counts the queued runs" "6 merge_group run(s)" "$why"
check_contains "the why names the queue commit" "${QHEAD:0:8}" "$why"
check_contains "the why says since when they have been queued" "run status queued, the youngest since $(jq -r '.workflow_runs[0].created_at' "$STUB_DIR/runs.json")" "$why"
check_absent   "the why holds no minute count, so --watch prints it once" " min" "$why"
check_contains "the why names runner starvation" "runner starvation, not a defect of the PR" "$why"
check_contains "the why says the entry can drop without a failed check" "without a failed check" "$why"
check_contains "the why links the reference" "references/merge-gate-watcher.md" "$why"
check_contains "the why names the capacity collector" "collect-runner-capacity.py" "$why"
check_contains "the why names the github-project skill" "github-project skill" "$why"
check_absent   "the why gives no ETA" "$ETA" "$why"
check          "no cmd is offered" "null" "$(jq -r '.next.cmd' <<<"$out")"
check          "the queued runs are counted" "6" "$(jq -r '.queue_entry.runs.queued' <<<"$out")"
check          "the ETA stays in the JSON" "1500" "$(jq -r '.queue_entry.eta' <<<"$out")"
tout=$(text)
check_contains "text report: NEXT is await-capacity" "NEXT: $CAP" "$tout"
check_absent   "text report: the in-queue line gives no ETA" "~25 min" "$tout"

echo "case: five runs green, Security still queued after 133 min (live jira-skill#358 shape) -> await-capacity"
fixture 133 "Lint:completed:success:76,CI:completed:success:1,Harness Verification:completed:success:115,Eval Validation:completed:success:106,Template Drift:completed:success:58,Security:queued:-:133"
out=$(status)
why=$(jq -r '.next.why' <<<"$out")
check          "NEXT is await-capacity" "$CAP" "$(jq -r '.next.action' <<<"$out")"
check_contains "the why counts only the queued run" "1 merge_group run(s)" "$why"
check_contains "the why names it" "(Security)" "$why"
check_contains "the why says since when" "since $(jq -r '.workflow_runs[5].created_at' "$STUB_DIR/runs.json")" "$why"

echo "case: one queue run in_progress, the rest queued -> wait, with the ETA"
fixture 75 "Lint:in_progress:-:75,CI:queued:-:75,Security:queued:-:75"
out=$(status)
check          "$IS_WAIT" "wait" "$(jq -r '.next.action' <<<"$out")"
check_contains "the wait carries GitHub's ETA" "~25 $ETA" "$(jq -r '.next.why' <<<"$out")"
check_contains "text report: the in-queue line keeps the ETA" "~25 min" "$(text)"

echo "case: an unfinished run in another state (pending) -> wait"
fixture 75 "CI:queued:-:75,Security:pending:-:75"
check "$IS_WAIT" "wait" "$(next_action)"

echo "case: entry old, but the queue runs were created only 5 min ago -> wait"
fixture 75 "CI:queued:-:5,Security:queued:-:5"
check "$IS_WAIT" "wait" "$(next_action)"

echo "case: the youngest queued run is below the threshold -> wait"
fixture 75 "CI:queued:-:75,Security:queued:-:5"
check "$IS_WAIT" "wait" "$(next_action)"

echo "case: a queue run finished red, the rest still queued -> wait (the red run can drop the entry)"
for red in failure cancelled timed_out; do
  fixture 75 "Lint:completed:$red:60,CI:queued:-:75,Security:queued:-:75"
  check "$red: $IS_WAIT" "wait" "$(next_action)"
done

echo "case: a queued run was re-run 5 min ago (created_at keeps its old value) -> wait"
fixture 75 "CI:queued:-:75"
jq '.workflow_runs[0].run_started_at = (now - 300 | todate)' "$STUB_DIR/runs.json" >"$STUB_DIR/runs.tmp" && mv "$STUB_DIR/runs.tmp" "$STUB_DIR/runs.json"
check "$IS_WAIT" "wait" "$(next_action)"

echo "case: threshold from the flag"
fixture 75 "$SIX"
check "--stuck-after 120 holds at wait" "wait" "$(next_action --stuck-after 120)"
check "--stuck-after 60 fires" "$CAP" "$(next_action --stuck-after 60)"

echo "case: total_count exceeds the rows read -> wait (an unread run may be in progress)"
fixture 75 "$SIX"
jq '.total_count = 150' "$STUB_DIR/runs.json" >"$STUB_DIR/runs.tmp" && mv "$STUB_DIR/runs.tmp" "$STUB_DIR/runs.json"
check "$IS_WAIT" "wait" "$(next_action)"

echo "case: entry younger than the threshold -> wait, runs endpoint not read"
fixture 10 "CI:queued:-:10"
check "$IS_WAIT" "wait" "$(next_action)"
check "runs endpoint not called" "no" "$(runs_called)"

echo "case: --watch keeps waiting on it and says why"
fixture 75 "$SIX"
rc=0; wout=$(watch --max-wait 2) || rc=$?
check          "--watch times out (exit 1)" "1" "$rc"
check_absent   "no ACTIONABLE return" "ACTIONABLE" "$wout"
check_contains "the heartbeat carries the starvation reason" "runner starvation" "$wout"
check_absent   "the heartbeat gives no ETA" "$ETA" "$wout"

exit "$fail"
