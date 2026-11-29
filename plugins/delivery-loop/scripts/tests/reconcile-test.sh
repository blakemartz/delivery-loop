#!/usr/bin/env bash
# Tests for lib/reconcile.jq (docs/delivery_graph_spec.md §5 `reconcile.jq`):
# the reconcile assertions of golden cases GC2, GC4, GC6, GC7, GC24 (record),
# GC25 (record), GC42 (record), GC43, GC44, GC45 (record), GC65, GC68 (the
# reconcile side of the `external` node kind, §4.1/§5) and GC69 (§12;
# §17 row A5, hardened by issue #47), plus the amended §5 rows of
# lib/transitions.jq that reconcile's records depend on (merged PR -> done from
# every open status; epic ready -> done; ready/blocked drift -> in-review;
# stale-claim reclaim from in-review/changes-requested/approved/ready), and
# GC72/GC73 (issue #52: applied_prs respects a reopen; stale agent claims are
# released from every open status that can hold one), and issue #72 (rule 5
# acts on open nodes only; rule-3 records carry an explicit `pr`), GC78 (issue
# #115, rule 10: a request-changes verdict at the PR's head sends an in-review
# or approved task to changes-requested), GC77
# (issue #102, rule 9: an approved task whose PR head moved goes back to
# in-review), GC79 (issue #122, rule 11: an approve verdict at the head of
# every PR of an in-review task sends it to approved) and GC80 (issue #122,
# rule 12: a comment verdict at the head of an in-review task's PR flags the
# task needs-human, once) and GC81 (issue #128: rules 10 and 11 plan nothing
# for a verdict whose author is not trusted).
#
# Offline. GC2/GC4/GC6/GC7 reuse the ready fixtures (fixtures/ready/); the other
# cases are sparse fixtures in fixtures/reconcile/, filled out by expand.jq.
# Every case asserts the exact record list, so a control node that wrongly gets
# a record fails the case too.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lib="$here/../lib"
fx="$here/fixtures/reconcile"
rfx="$here/fixtures/ready"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/dl-reconcile-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fails=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1" >&2; shift; for l in "$@"; do echo "        $l" >&2; done; fails=1; }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want: $2" "got:  $3"; fi; }

now=1798761600 # 2027-01-01T00:00:00Z, expand.jq's fixture_now

# run_sparse <fixture> [input filter]: `reconcile_plan` over a sparse fixture; the
# records go to $tmp/out, stderr to $tmp/err.
run_sparse() {
  jq -c -L "$lib" -L "$fx" "include \"expand\"; include \"reconcile\";
    full_input | ${2:-.} | reconcile_plan" "$fx/$1.json" >"$tmp/plan" 2>"$tmp/err"
  split_plan
}
# run_nodes <ready fixture>: `reconcile_plan` over a full node array, no PRs.
run_nodes() {
  jq -c -L "$lib" --argjson now "$now" 'include "reconcile";
    {nodes: ., prs: [], now: $now} | reconcile_plan' "$rfx/$1" >"$tmp/plan" 2>"$tmp/err"
  split_plan
}
# split_plan: $tmp/plan ({records, warnings}) -> the records array in $tmp/out,
# and each warning appended to $tmp/err as a "warn: …" line, as graph.sh
# reconcile prints them.
split_plan() {
  jq -c '.records' "$tmp/plan" >"$tmp/out"
  jq -r '.warnings[] | "warn: \(.)"' "$tmp/plan" >>"$tmp/err"
}
# moves: the records in $tmp/out as "<op> <id> <from>-><to>" strings.
moves() { jq -c '[.[] | "\(.op) \(.id) \(.from)->\(.to)"]' "$tmp/out"; }
# stderr_has <name> <substring>
stderr_has() {
  if grep -qF -- "$2" "$tmp/err"; then pass "$1"
  else fail "$1" "stderr lacks: $2" "stderr: $(cat "$tmp/err")"; fi
}

# --- rule 8 warnings, and the rule 1/2 records on the ready fixtures -----------------
run_nodes gc2.json
stderr_has "GC2 reconcile warns on a cancelled dep" \
  "warn: gc2-blocked: blocked on cancelled dep gc2-dep-cancelled"
eq "GC2 the cancelled dep never unblocks (no records)" '[]' "$(moves)"

run_nodes gc4.json
eq "GC4 needs_human, deps done, blocked -> no blocked -> ready (control unblocks)" \
  '["transition gc4-unflagged blocked->ready"]' "$(moves)"

run_nodes gc6.json
stderr_has "GC6 reconcile warns on the cycle" "warn: cycle: gc6-a → gc6-b → gc6-a"
eq "GC6 cycle members are not ready: both ready -> blocked" \
  '["transition gc6-a ready->blocked","transition gc6-b ready->blocked"]' "$(moves)"

# A 3-node SCC whose representative cycle skips one member names the members.
jq '[.[] | if .id == "gc6-b" then .deps += [{id: "gc6-c", via: null}] else . end]
    + [(.[] | select(.id == "gc6-a") | .id = "gc6-c" | .deps = [{id: "gc6-a", via: null}])]' \
  "$rfx/gc6.json" >"$tmp/scc.json"
jq -c -L "$lib" --argjson now "$now" 'include "reconcile";
  {nodes: ., prs: [], now: $now} | reconcile_plan' "$tmp/scc.json" >"$tmp/plan" 2>"$tmp/err"
split_plan
stderr_has "reconcile names the SCC members the cycle misses" \
  "warn: cycle: gc6-a → gc6-b → gc6-a (SCC: gc6-a, gc6-b, gc6-c)"
eq "reconcile warns once per SCC, not once per cycle" 1 "$(grep -c 'warn: cycle:' "$tmp/err")"

run_nodes gc7.json
stderr_has "GC7 reconcile warns on an unknown dep" "warn: gc7-orphan: unknown dep gc7-missing"
eq "GC7 the unknown dep is unmet: ready -> blocked" \
  '["transition gc7-orphan ready->blocked"]' "$(moves)"
if grep -q 'gc7-control' "$tmp/err"; then fail "GC7 control has no warning" "$(cat "$tmp/err")"
else pass "GC7 control has no warning"; fi

# --- rule 5: stale agent claims -----------------------------------------------------
# Staleness compares instants: gc24-offset is 4.5h old (lexically 1.5h) and
# gc24-offset-fresh 2.5h old (lexically 4.5h), so a raw-string or offset-dropping
# parse fails one of them.
run_sparse gc24
eq "GC24 agent claim idle >4h, no PR -> one reclaim record (offsets normalized)" \
  '["reclaim gc24-stale claimed->ready","reclaim gc24-offset claimed->ready"]' "$(moves)"
eq "GC24 reclaim reason keeps the v0.1.4 RECLAIMED text" \
  '"RECLAIMED: agent claim was idle >4h with no open PR; task is ready again."' \
  "$(jq -c '.[0].reason' "$tmp/out")"
eq "GC24 records carry exactly {op, id, from, to, reason}" '[["from","id","op","reason","to"]]' \
  "$(jq -c '[.[] | keys] | unique' "$tmp/out")"
# Any open PR for the node (agent or not) protects the claim (GC33's reaper).
# Without it, the in-review node's stale claim is released too (GC73).
run_sparse gc24 '.prs = []'
eq "GC24 without the PR, the in-review stale claim is released as well (GC73)" \
  '["reclaim gc24-stale claimed->ready","reclaim gc24-has-pr in-review->ready","reclaim gc24-offset claimed->ready"]' \
  "$(moves)"
eq "GC24 without the PR: no warnings" '' "$(cat "$tmp/err")"

# GC73 (issue #52, O2): v0.1.4 released any stale claim:agent with no open PR,
# whatever its status label. A stale agent claim on an in-review /
# changes-requested / approved node (its PR closed unmerged, or none) or on a
# ready node (claim drift; N-2: a live CLAIM comment with no assignee) is
# released to ready. An open PR, a fresh claim or a human claim protects it.
run_sparse gc73
eq "GC73 stale agent claims released from in-review (closed-unmerged PR), changes-requested, approved, ready" \
  '["reclaim gc73-in-review in-review->ready","reclaim gc73-changes changes-requested->ready","reclaim gc73-approved approved->ready","reclaim gc73-orphan ready->ready"]' \
  "$(moves)"
eq "GC73 every release is a RECLAIMED record (the claim is cleared)" \
  '["reclaim"]|["RECLAIMED: agent claim was idle >4h with no open PR; task is ready again."]' \
  "$(jq -c 'map(.op) | unique' "$tmp/out")|$(jq -c 'map(.reason) | unique' "$tmp/out")"
eq "GC73 no record for the open-PR, fresh and human claims; no warnings" '[]|' \
  "$(jq -c '[.[] | select(.id == "gc73-open-pr" or .id == "gc73-fresh" or .id == "gc73-human")]' "$tmp/out")|$(cat "$tmp/err")"
# A released ready node is unclaimed in the working copy: no later rule sees
# the claim (a reclaim cannot be followed by a ping or a second reclaim).
run_sparse gc73 '.now += 30 * 24 * 3600'
eq "GC73 a month later: the same four releases, the human claim gets its one ping" \
  '["reclaim gc73-in-review in-review->ready","reclaim gc73-changes changes-requested->ready","reclaim gc73-approved approved->ready","reclaim gc73-orphan ready->ready","reclaim gc73-fresh in-review->ready","ping gc73-human in-review->in-review"]' \
  "$(moves)"
# needs_human still freezes the claim, from any status.
run_sparse gc73 '.nodes |= map(.needs_human = true)'
eq "GC73 needs_human: no release from any status" '[]' "$(jq -c '[.[] | select(.op == "reclaim")]' "$tmp/out")"

# --- rule 3: merged PR -> done ---------------------------------------------------------
run_sparse gc25
eq "GC25 merged PR -> x done, its dependent -> ready in the same pass" \
  '["transition gc25-x in-review->done","transition gc25-dependent blocked->ready"]' "$(moves)"
eq "GC25 only the rule-3 record carries pr" '[true,false]' "$(jq -c 'map(has("pr"))' "$tmp/out")"

run_sparse gc42
eq "GC42 merged agent PR into the node's target release/x -> done (wrong base, non-agent: none)" \
  '["transition 42 approved->done"]' "$(moves)"
eq "GC42 the done record names the PR" '"PR #142 merged into release/x"' \
  "$(jq -c '.[0].reason' "$tmp/out")"
# Issue #72: a rule-3 record carries the PR its reason names as an explicit
# `pr` number, on top of the usual fields, so a backend need not parse it.
eq "GC42 the done record carries pr: <the merged PR's number>" 142 "$(jq -c '.[0].pr' "$tmp/out")"
eq "GC42 a rule-3 record is exactly {op, id, from, to, reason, pr}" \
  '["from","id","op","pr","reason","to"]' "$(jq -c '.[0] | keys' "$tmp/out")"
# The amended §5 row: every open status may go done on a merged PR (label drift,
# human-driven PRs), never a closed one.
for s in blocked ready claimed in-review changes-requested approved; do
  run_sparse gc42 ".nodes[0].status = \"$s\""
  eq "GC42 merged PR -> done from $s" "[\"transition 42 $s->done\"]" "$(moves)"
done
run_sparse gc42 '.nodes[0].status = "cancelled"'
eq "GC42 a cancelled node is not reopened as done" '[]' "$(moves)"
# Several merged PRs for one node: one record, naming the newest PR.
run_sparse gc42 '.prs += [.prs[0] | .number = 150 | .url = "https://forge.example/pr/150"]'
eq "GC42 two merged PRs for one node -> one record, newest PR" '["PR #150 merged into release/x"]' \
  "$(jq -c 'map(.reason)' "$tmp/out")"
eq "GC42 the record's pr is the newest PR, the one its reason names" '[150]' "$(jq -c 'map(.pr)' "$tmp/out")"
# The base is checked per PR before picking the newest: a newer merge into another
# base (a cherry-pick into main) must not hide the merge into target_branch.
run_sparse gc42 '.nodes = [.nodes[0] | .id = "1"]
                 | .prs = ([{number: 10, state: "merged", task_id: "1", base: "release/x"},
                            {number: 12, state: "merged", task_id: "1", base: "main"}]
                           | map(full_pr))'
eq "GC42 older merge into target, newer merge into main -> 1 done" \
  '["transition 1 approved->done"]' "$(moves)"
eq "GC42 the record names the qualifying PR, not the newer off-base one" \
  '"PR #10 merged into release/x"|10' "$(jq -c '.[0].reason' "$tmp/out")|$(jq -c '.[0].pr' "$tmp/out")"
# A promotion PR targets promote_to (§9): head T, base P.
run_sparse gc42 '.nodes[0] |= (.kind = "promote" | .status = "in-review" | .promote_to = "main")
                 | .prs[0].base = "main"'
eq "GC42 merged promotion PR into promote_to -> promote node done" \
  '["transition 42 in-review->done"]' "$(moves)"

# GC72 (issue #52, O1): a human reopened task X whose merged PR #172 reconcile
# already applied (applied_prs) stays open: rule 3 acts once per (node, PR), so
# the merged-PR feed never re-closes it. The same board without applied_prs
# closes X and unblocks its dependent, and a newer merged PR still closes X.
run_sparse gc72
eq "GC72 reopened task, its merged PR in applied_prs -> no record (dependent stays blocked)" '[]' "$(moves)"
eq "GC72 skipping an applied PR is a filter, not a warning" '' "$(cat "$tmp/err")"
run_sparse gc72 '.nodes[0].applied_prs = []'
eq "GC72 the same board without applied_prs -> 72 done, 73 ready" \
  '["transition 72 ready->done","transition 73 blocked->ready"]' "$(moves)"
run_sparse gc72 '.prs += [.prs[0] | .number = 180 | .url = "https://forge.example/pr/180"]'
eq "GC72 a newer merged PR not yet applied closes the reopened task" \
  '["PR #180 merged into main"]' "$(jq -c '[.[] | select(.id == "72") | .reason]' "$tmp/out")"
run_sparse gc72 '.nodes[0].applied_prs = [100, 172]
                 | .prs = [.prs[0] | ., (.number = 100 | .url = "https://forge.example/pr/100")]'
eq "GC72 every merged PR already applied -> no record" '[]' "$(moves)"

# --- rule 4: open PR -> in-review --------------------------------------------------------
run_sparse gc43
eq "GC43 claimed + open agent PR -> claimed -> in-review (non-agent PR: none)" \
  '["transition gc43-claimed claimed->in-review"]' "$(moves)"

# GC69: status drift. An open agent PR whose node drifted to ready/blocked is
# repaired to in-review. Rule 4 runs before rules 1/2, so neither the done dep
# (blocked -> ready) nor the unmet dep (ready -> blocked) wins.
run_sparse gc69
eq "GC69 open agent PR on a ready/blocked node -> in-review (non-agent PR: none)" \
  '["transition gc69-ready ready->in-review","transition gc69-blocked blocked->in-review","transition gc69-ready-unmet ready->in-review"]' \
  "$(moves)"
eq "GC69 the drift record names the PR" '"open PR #69"' "$(jq -c '.[0].reason' "$tmp/out")"

# --- rule 9: approved, no approve verdict at the PR head -> in-review ----------------------
# GC77 (issues #102, #111, #115): an approval covers one head. An approved task
# with an open agent PR that has no approve verdict at its head goes back to
# in-review: a head pushed after the approval (the latest approve verdict
# names another head), a head whose approve was superseded by a comment verdict
# (gc77-rc: reviewed, not approved), and an approval recorded with no verdict
# at all (gc77-hand). A PR approved at its head, a non-agent PR, a closed PR
# and a node that is not approved get no record; needs_human does not freeze
# the repair (a human's push is re-reviewed too).
gc77_moves='["transition gc77-moved approved->in-review","transition gc77-two approved->in-review","transition gc77-flagged approved->in-review","transition gc77-rc approved->in-review","transition gc77-hand approved->in-review"]'
run_sparse gc77
eq "GC77 approved + open agent PR not approved at its head -> in-review (controls: none)" \
  "$gc77_moves" "$(moves)"
eq "GC77 the head did not move (an approve there, superseded by a comment verdict): the reason says so" \
  '"PR #781 has no approve verdict at its current head 4c4c4c4"' "$(jq -c '.[3].reason' "$tmp/out")"
eq "GC77 the head did not move (an approval with no verdict anywhere): the reason says so" \
  '"PR #782 has no approve verdict at its current head 4a4d4a4"' "$(jq -c '.[4].reason' "$tmp/out")"
eq "GC77 an approve trailer that differs from the head only in case is not a moved head" \
  '"PR #771 has no approve verdict at its current head d4c5c18"' \
  "$(run_sparse gc77 '.prs[0].approved_head_sha = (.prs[0].head_sha | ascii_upcase)'; jq -c '.[0].reason' "$tmp/out")"
run_sparse gc77
eq "GC77 the record names the PR and its new head" \
  '"PR #771 head moved to d4c5c18 since its approval"' "$(jq -c '.[0].reason' "$tmp/out")"
eq "GC77 several unreviewed PRs for one task: the lowest number names the record" \
  '"PR #777 head moved to 7777777 since its approval"' "$(jq -c '.[1].reason' "$tmp/out")"
eq "GC77 records carry exactly {op, id, from, to, reason}; no warnings" '[["from","id","op","reason","to"]]|' \
  "$(jq -c '[.[] | keys] | unique' "$tmp/out")|$(cat "$tmp/err")"
# The fix line graph.sh reconcile --fix prints for the record (graph.sh's format).
eq "GC77 the fix line reads approved -> in-review: PR #N head moved to <sha7> since its approval" \
  'transition gc77-moved approved -> in-review: PR #771 head moved to d4c5c18 since its approval' \
  "$(jq -r '.[0] | "\(.op) \(.id) \(.from) -> \(.to): \(.reason)"' "$tmp/out")"
# The same reason from each adapter's own normalization, not a hand-set
# `approved_head_sha`: approved at an older head, then approved at the current
# head, and that approval dismissed (github, gitea) or revoked (gitlab). The head
# did not move since the approval that the node records, so the reason must not
# say it did. Control: without the dismissed or revoked approval the head moved.
bk="$here/../backends"
AH=aaaaaaa000000000000000000000000000000000; AO=bbbbbbb000000000000000000000000000000000
# adapter_reason <adapter pr json>: rule 9's reason for an approved task with that PR.
adapter_reason() {
  jq -c -L "$lib" -L "$fx" --argjson pr "$1" 'include "expand"; include "reconcile";
    {nodes: [{id: "gc77-forge", status: "approved"}], prs: []} | full_input | .prs = [$pr]
    | reconcile_plan | .records | map("\(.from)->\(.to): \(.reason)")' <<<null
}
gh_fpr() { # <reviews json>
  jq -c -L "$lib" -L "$bk" --arg h "$AH" --argjson r "$1" 'include "forge-github";
    {number: 5, url: "u", state: "OPEN", headRefName: "h", baseRefName: "main", headRefOid: $h,
     mergeStateStatus: "CLEAN", statusCheckRollup: [], body: "Delivery-Task: gc77-forge",
     labels: [{name: "agent-authored"}], comments: [], reviews: $r, author: {login: "a"}} | gh_pr("local")' <<<null
}
gt_fpr() { # <reviews json>
  jq -c -L "$lib" -L "$bk" --arg h "$AH" --argjson r "$1" 'include "forge-gitea";
    {pr: {number: 5, html_url: "u", state: "open", merged: false, mergeable: true, body: "Delivery-Task: gc77-forge",
          head: {ref: "h", sha: $h}, base: {ref: "main"}, labels: [{name: "agent-authored"}], user: {login: "a"}},
     statuses: [], comments: [], reviews: $r, trusted: ["r"]} | gt_pr("local")' <<<null
}
gl_fpr() { # <notes json>
  jq -c -L "$lib" -L "$bk" --arg h "$AH" --argjson n "$1" 'include "forge-gitlab";
    {mr: {iid: 5, web_url: "u", state: "opened", source_branch: "h", target_branch: "main", sha: $h,
          detailed_merge_status: "mergeable", description: "Delivery-Task: gc77-forge",
          labels: ["agent-authored"], author: {username: "a"}}, notes: $n, trusted: ["q", "r"]} | gl_pr("local")' <<<null
}
moved='["approved->in-review: PR #5 head moved to aaaaaaa since its approval"]'
stays='["approved->in-review: PR #5 has no approve verdict at its current head aaaaaaa"]'
gh_old="{\"state\":\"APPROVED\",\"body\":\"ok\\n\\nReviewed-Head: $AO\",\"author\":{\"login\":\"r\"},\"authorAssociation\":\"MEMBER\",\"submittedAt\":\"2026-01-01T00:00:00Z\"}"
gh_dis="{\"state\":\"DISMISSED\",\"body\":\"ok\\n\\nReviewed-Head: $AH\",\"author\":{\"login\":\"r\"},\"authorAssociation\":\"MEMBER\",\"submittedAt\":\"2026-01-02T00:00:00Z\"}"
eq "GC77 github: approved at an older head, the approve at the head dismissed -> not a moved head" \
  "$stays" "$(adapter_reason "$(gh_fpr "[$gh_old,$gh_dis]")")"
eq "GC77 github control: approved at an older head only -> head moved" \
  "$moved" "$(adapter_reason "$(gh_fpr "[$gh_old]")")"
gt_old="{\"state\":\"APPROVED\",\"dismissed\":false,\"body\":\"ok\\n\\nReviewed-Head: $AO\",\"user\":{\"login\":\"r\"},\"submitted_at\":\"2026-01-01T00:00:00Z\"}"
gt_dis="{\"state\":\"APPROVED\",\"dismissed\":true,\"body\":\"ok\\n\\nReviewed-Head: $AH\",\"user\":{\"login\":\"r\"},\"submitted_at\":\"2026-01-02T00:00:00Z\"}"
eq "GC77 gitea: approved at an older head, the approve at the head dismissed -> not a moved head" \
  "$stays" "$(adapter_reason "$(gt_fpr "[$gt_old,$gt_dis]")")"
eq "GC77 gitea control: approved at an older head only -> head moved" \
  "$moved" "$(adapter_reason "$(gt_fpr "[$gt_old]")")"
gl_old="{\"system\":false,\"body\":\"## Adversarial review — verdict: APPROVE\\n\\nReviewed-Head: $AO\",\"author\":{\"username\":\"q\"},\"created_at\":\"2026-01-01T00:00:00Z\"}"
gl_new="{\"system\":false,\"body\":\"## Adversarial review — verdict: APPROVE\\n\\nReviewed-Head: $AH\",\"author\":{\"username\":\"r\"},\"created_at\":\"2026-01-02T00:00:00Z\"}"
gl_rev="{\"system\":true,\"body\":\"unapproved this merge request\",\"author\":{\"username\":\"r\"},\"created_at\":\"2026-01-03T00:00:00Z\"}"
eq "GC77 gitlab: approved at an older head, the approval of the head revoked -> not a moved head" \
  "$stays" "$(adapter_reason "$(gl_fpr "[$gl_old,$gl_new,$gl_rev]")")"
eq "GC77 gitlab control: approved at an older head only -> head moved" \
  "$moved" "$(adapter_reason "$(gl_fpr "[$gl_old]")")"
# GC81 (issue #128): a verdict counts only from a trusted author (§4.2). An
# APPROVE or a REQUEST_CHANGES at the head by anyone else, normalized by each
# adapter, leaves an in-review task where it is: rules 10 and 11 plan nothing
# (and neither does rule 12). Control: the same verdict by a trusted author.
# trust_records <adapter pr json>: every record for an in-review task with that PR.
trust_records() {
  jq -c -L "$lib" -L "$fx" --argjson pr "$1" 'include "expand"; include "reconcile";
    {nodes: [{id: "gc77-forge", status: "in-review"}], prs: []} | full_input | .prs = [$pr]
    | reconcile_plan | .records | map("\(.from)->\(.to): \(.reason)")' <<<null
}
r10='["in-review->changes-requested: PR #5 has a request-changes verdict at its head aaaaaaa"]'
r11='["in-review->approved: PR #5 has an approve verdict at its head aaaaaaa"]'
gh_v() { # <state> <association>
  printf '[{"state":"%s","body":"v\\n\\nReviewed-Head: %s","author":{"login":"x"},"authorAssociation":"%s","submittedAt":"2026-01-01T00:00:00Z"}]' "$1" "$AH" "$2"
}
gt_v() { # <state> <login>
  printf '[{"state":"%s","dismissed":false,"body":"v\\n\\nReviewed-Head: %s","user":{"login":"%s"},"submitted_at":"2026-01-01T00:00:00Z"}]' "$1" "$AH" "$2"
}
gl_v() { # <VERDICT> <username>
  printf '[{"system":false,"body":"## Adversarial review — verdict: %s\\n\\nReviewed-Head: %s","author":{"username":"%s"},"created_at":"2026-01-01T00:00:00Z"}]' "$1" "$AH" "$2"
}
eq "GC81 github: an untrusted APPROVE at the head -> rule 11 plans nothing" '[]' "$(trust_records "$(gh_fpr "$(gh_v APPROVED NONE)")")"
eq "GC81 github: an untrusted REQUEST_CHANGES at the head -> rule 10 plans nothing" '[]' "$(trust_records "$(gh_fpr "$(gh_v CHANGES_REQUESTED NONE)")")"
eq "GC81 github control: a trusted APPROVE -> approved (rule 11)" "$r11" "$(trust_records "$(gh_fpr "$(gh_v APPROVED COLLABORATOR)")")"
eq "GC81 github control: a trusted REQUEST_CHANGES -> changes-requested (rule 10)" "$r10" "$(trust_records "$(gh_fpr "$(gh_v CHANGES_REQUESTED COLLABORATOR)")")"
eq "GC81 gitea: an untrusted APPROVE at the head -> rule 11 plans nothing" '[]' "$(trust_records "$(gt_fpr "$(gt_v APPROVED x)")")"
eq "GC81 gitea: an untrusted REQUEST_CHANGES at the head -> rule 10 plans nothing" '[]' "$(trust_records "$(gt_fpr "$(gt_v REQUEST_CHANGES x)")")"
eq "GC81 gitea control: a trusted APPROVE -> approved (rule 11)" "$r11" "$(trust_records "$(gt_fpr "$(gt_v APPROVED r)")")"
eq "GC81 gitea control: a trusted REQUEST_CHANGES -> changes-requested (rule 10)" "$r10" "$(trust_records "$(gt_fpr "$(gt_v REQUEST_CHANGES r)")")"
eq "GC81 gitlab: an untrusted APPROVE at the head -> rule 11 plans nothing" '[]' "$(trust_records "$(gl_fpr "$(gl_v APPROVE x)")")"
eq "GC81 gitlab: an untrusted REQUEST_CHANGES at the head -> rule 10 plans nothing" '[]' "$(trust_records "$(gl_fpr "$(gl_v REQUEST_CHANGES x)")")"
eq "GC81 gitlab control: a trusted APPROVE -> approved (rule 11)" "$r11" "$(trust_records "$(gl_fpr "$(gl_v APPROVE r)")")"
eq "GC81 gitlab control: a trusted REQUEST_CHANGES -> changes-requested (rule 10)" "$r10" "$(trust_records "$(gl_fpr "$(gl_v REQUEST_CHANGES r)")")"
# An approved task whose only approve at the head is untrusted is not approved
# there: rule 9 sends it back to review.
eq "GC81: an approved task whose approve at the head is untrusted -> in-review (rule 9)" \
  "$stays" "$(adapter_reason "$(gh_fpr "$(gh_v APPROVED NONE)")")"
run_sparse gc77 '.prs |= map(.reviewed_at_head = true | .approved_at_head = true | .verdict_at_head = "approve" | .approved_head_sha = .head_sha)'
eq "GC77 control: every PR approved at its head -> no approved task moves (the in-review control is rule 11's)" \
  '["transition gc77-in-review in-review->approved"]' "$(moves)"
run_sparse gc77 '.prs |= map(.reviewed_at_head = true)'
eq "GC77 every head reviewed, none newly approved: the same five records" \
  "$gc77_moves" "$(moves)"
# A merged PR outranks the bounce (rule 3 runs first): the task is done.
run_sparse gc77 '.prs |= map(if .number == 771 then .state = "merged" else . end)'
eq "GC77 the PR merged meanwhile -> done, not in-review" '["transition gc77-moved approved->done"]' \
  "$(jq -c '[.[] | select(.id == "gc77-moved") | "\(.op) \(.id) \(.from)->\(.to)"]' "$tmp/out")"

# --- rule 10: request-changes at the PR head -> changes-requested --------------------------
# GC78 (issue #115): the latest verdict at the head of an open agent PR is a
# request-changes, and the node is still in-review (the reviewer's transition
# was never made) or approved (an approve the request-changes superseded, at
# the same head or after a push). Reconcile sends the task to
# changes-requested, so the tick's patch rule takes it. Controls: a claimed
# node (rule 4 first: in-review), a node already changes-requested, a comment
# or approve verdict at the head (never changes-requested: the approve is rule
# 11's, the comment rule 12's), a non-agent PR, a closed PR, a promote node.
run_sparse gc78
eq "GC78 in-review or approved + request-changes at the PR head -> changes-requested (controls: none; the approve and comment heads are rules 11 and 12)" \
  '["transition gc78-claimed claimed->in-review","transition gc78-stall in-review->changes-requested","transition gc78-same approved->changes-requested","transition gc78-older approved->changes-requested","transition gc78-two in-review->changes-requested","transition gc78-flagged approved->changes-requested","transition gc78-approve in-review->approved","flag gc78-comment in-review->in-review"]' \
  "$(moves)"
eq "GC78 the record names the PR and its head" \
  '"PR #881 has a request-changes verdict at its head 57a1157"' "$(jq -c '.[1].reason' "$tmp/out")"
eq "GC78 several such PRs for one task: the lowest number names the record" \
  '"PR #885 has a request-changes verdict at its head 5555555"' "$(jq -c '.[4].reason' "$tmp/out")"
eq "GC78 records carry exactly {op, id, from, to, reason}; no warnings" '[["from","id","op","reason","to"]]|' \
  "$(jq -c '[.[] | keys] | unique' "$tmp/out")|$(cat "$tmp/err")"
eq "GC78 the fix line reads approved -> changes-requested: PR #N has a request-changes verdict at its head <sha7>" \
  'transition gc78-same approved -> changes-requested: PR #882 has a request-changes verdict at its head 5a5e5a5' \
  "$(jq -r '.[2] | "\(.op) \(.id) \(.from) -> \(.to): \(.reason)"' "$tmp/out")"
# The next pass: the claimed node that rule 4 moved is in-review now, so rule 10 takes it.
run_sparse gc78 '.nodes |= map(if .id == "gc78-claimed" then .status = "in-review"
                                elif (.id | test("stall|same|older|two|flagged")) then .status = "changes-requested"
                                elif .id == "gc78-approve" then .status = "approved"
                                elif .id == "gc78-comment" then .needs_human = true
                                else . end)'
eq "GC78 the pass after: only the node rule 4 repaired is left to move" \
  '["transition gc78-claimed in-review->changes-requested"]' "$(moves)"
run_sparse gc78 '.prs |= map(if .verdict_at_head == "request-changes" then .verdict_at_head = "comment" else . end)'
eq "GC78 control: a comment verdict at the head moves nothing to changes-requested" '[]' \
  "$(jq -c '[.[] | select(.to == "changes-requested")]' "$tmp/out")"
# A merged PR outranks the move (rule 3 runs first): the task is done.
run_sparse gc78 '.prs |= map(if .number == 881 then .state = "merged" else . end)'
eq "GC78 the PR merged meanwhile -> done, not changes-requested" '["transition gc78-stall in-review->done"]' \
  "$(jq -c '[.[] | select(.id == "gc78-stall") | "\(.op) \(.id) \(.from)->\(.to)"]' "$tmp/out")"

# applied <fixture>: the fixture's input filter that applies the records in
# $tmp/out to the sparse nodes (a move sets the status, a flag sets
# needs_human), for the pass after.
applied() {
  jq -r 'map({key: .id, value: {to, flag: (.op == "flag")}}) | from_entries
         | ".nodes |= map((\(tojson)[.id]) as $r | if $r == null then . else .status = $r.to | if $r.flag then .needs_human = true else . end end)"' "$tmp/out"
}

# --- rule 11: an approve at the head of every PR of an in-review task -> approved ----------
# GC79 (issue #122): the approve-side twin of rule 10. The latest verdict at
# the head of the task's open agent PR is an approve, and the node is still
# in-review (the reviewer's transition was never made): reconcile records it,
# so the merge rule (or a human) takes the PR. Controls: a task with one PR
# approved and one not (rule 9 would send it straight back), a claimed node
# (rule 4 first), an approved and a changes-requested node, a head with no
# verdict, a non-agent PR, a closed PR, a promote node, and a task with an
# approve on one PR and a request-changes on another (rule 10's).
run_sparse gc79
eq "GC79 in-review + every open agent PR approved at its head -> approved (controls: none)" \
  '["transition gc79-claimed claimed->in-review","transition gc79-rc in-review->changes-requested","transition gc79-stall in-review->approved","transition gc79-two in-review->approved","transition gc79-flagged in-review->approved"]' \
  "$(moves)"
eq "GC79 the record names the PR and its head" \
  '"PR #901 has an approve verdict at its head a99409e"' "$(jq -c '.[2].reason' "$tmp/out")"
eq "GC79 several approved PRs for one task: the lowest number names the record" \
  '"PR #902 has an approve verdict at its head 2222222"' "$(jq -c '.[3].reason' "$tmp/out")"
eq "GC79 records carry exactly {op, id, from, to, reason}; no warnings" '[["from","id","op","reason","to"]]|' \
  "$(jq -c '[.[] | keys] | unique' "$tmp/out")|$(cat "$tmp/err")"
eq "GC79 the fix line reads in-review -> approved: PR #N has an approve verdict at its head <sha7>" \
  'transition gc79-stall in-review -> approved: PR #901 has an approve verdict at its head a99409e' \
  "$(jq -r '.[2] | "\(.op) \(.id) \(.from) -> \(.to): \(.reason)"' "$tmp/out")"
# The next pass: rule 9 sends none of them back, and rule 11 takes the node rule 4 repaired.
pass1=$(applied)
run_sparse gc79 "$pass1"
eq "GC79 the pass after: only the node rule 4 repaired is left to move (rule 9 bounces nothing)" \
  '["transition gc79-claimed in-review->approved"]' "$(moves)"
run_sparse gc79 "$pass1 | .nodes |= map(if .id == \"gc79-claimed\" then .status = \"approved\" else . end)"
eq "GC79 the pass after that plans nothing" '[]' "$(moves)"
# Why one unapproved PR stops rule 11: were the node approved, rule 9 would undo it.
run_sparse gc79 '.nodes |= map(if .id == "gc79-mixed" then .status = "approved" else . end)'
eq "GC79 control: a task with one PR not approved at its head, were it approved, goes straight back (rule 9)" \
  '["transition gc79-mixed approved->in-review"]' \
  "$(jq -c '[.[] | select(.id == "gc79-mixed") | "\(.op) \(.id) \(.from)->\(.to)"]' "$tmp/out")"
# A merged PR outranks the move (rule 3 runs first): the task is done.
run_sparse gc79 '.prs |= map(if .number == 901 then .state = "merged" else . end)'
eq "GC79 the PR merged meanwhile -> done, not approved" '["transition gc79-stall in-review->done"]' \
  "$(jq -c '[.[] | select(.id == "gc79-stall") | "\(.op) \(.id) \(.from)->\(.to)"]' "$tmp/out")"

# --- rule 12: a comment verdict at the PR head -> flagged needs-human, once -----------------
# GC80 (issue #122): the latest verdict at the head of an in-review task's open
# agent PR is a comment. It decides nothing, and another review would only add
# another: one flag record hands the node to a human. Controls: a node already
# needs_human (flagged once), a task with a request-changes on another PR (rule
# 10's), an approved node (rule 9 first: in-review) and a claimed node (rule 4
# first), a head with no verdict and one whose only verdict was dismissed (the
# tick reviews both), a changes-requested node, a non-agent PR, a closed PR, a
# promote node.
run_sparse gc80
eq "GC80 in-review + a comment verdict at the PR head -> one flag record (controls: none)" \
  '["transition gc80-claimed claimed->in-review","transition gc80-rc in-review->changes-requested","transition gc80-approved approved->in-review","flag gc80-comment in-review->in-review","flag gc80-two in-review->in-review","flag gc80-both in-review->in-review"]' \
  "$(moves)"
eq "GC80 the reason is the comment for the node: it names the PR, its head, and what a human does" \
  '"REVIEW-NEEDS-HUMAN: PR #921 has only a comment verdict at its head c0ffee0. A comment verdict decides nothing, so the loop does not review that head again: post an approve or request-changes verdict at it, or push a new head, then clear needs-human."' \
  "$(jq -c '.[3].reason' "$tmp/out")"
eq "GC80 several such PRs for one task: the lowest number names the record" \
  'PR #922 has only a comment verdict at its head 2222222' \
  "$(jq -r '.[4].reason | capture("(?<m>PR #[0-9]+ has only a comment verdict at its head [0-9a-f]+)") | .m' "$tmp/out")"
eq "GC80 records carry exactly {op, id, from, to, reason}; no warnings" '[["from","id","op","reason","to"]]|' \
  "$(jq -c '[.[] | keys] | unique' "$tmp/out")|$(cat "$tmp/err")"
eq "GC80 the fix line reads flag <id> in-review -> in-review: REVIEW-NEEDS-HUMAN: …" \
  'flag gc80-comment in-review -> in-review: REVIEW-NEEDS-HUMAN: PR #921' \
  "$(jq -r '.[3] | "\(.op) \(.id) \(.from) -> \(.to): \(.reason)"' "$tmp/out" | cut -c1-69)"
# The next pass: every flagged node is left alone; the nodes rules 9 and 4 sent
# to in-review are flagged now.
run_sparse gc80 "$(applied)"
eq "GC80 the pass after: flagged once (no second record); the nodes rules 9 and 4 repaired are flagged" \
  '["flag gc80-approved in-review->in-review","flag gc80-claimed in-review->in-review"]' "$(moves)"
run_sparse gc80 '.nodes |= map(if (.id | test("comment|two|both|approved|claimed")) then .status = "in-review" | .needs_human = true
                                elif .id == "gc80-rc" then .status = "changes-requested" else . end)'
eq "GC80 the pass after that plans nothing" '[]' "$(moves)"
# A human who clears the flag without settling the verdict is told again.
run_sparse gc80 '.nodes |= map(if .id == "gc80-flagged" then .needs_human = false else . end)'
eq "GC80 the flag cleared with the comment verdict still the latest at the head -> flagged again" \
  '["flag gc80-flagged in-review->in-review"]' \
  "$(jq -c '[.[] | select(.id == "gc80-flagged") | "\(.op) \(.id) \(.from)->\(.to)"]' "$tmp/out")"
# A flag record skips the transition table (it moves nothing) and marks the working copy.
eq "GC80 a flagged node gets no other record in the pass, and a stale agent claim on it is not reclaimed" \
  '["flag gc80-comment in-review->in-review"]' \
  "$(run_sparse gc80 '.nodes |= map(if .id == "gc80-comment" then .claim = {actor: "a", run: "r", at: "2026-01-01T00:00:00Z", by: "agent"} | .updated_at = "2026-12-01T00:00:00Z" else . end)'
     jq -c '[.[] | select(.id == "gc80-comment") | "\(.op) \(.id) \(.from)->\(.to)"]' "$tmp/out")"
# A merged PR outranks the flag (rule 3 runs first): the task is done.
run_sparse gc80 '.prs |= map(if .number == 921 then .state = "merged" else . end)'
eq "GC80 the PR merged meanwhile -> done, not flagged" '["transition gc80-comment in-review->done"]' \
  "$(jq -c '[.[] | select(.id == "gc80-comment") | "\(.op) \(.id) \(.from)->\(.to)"]' "$tmp/out")"

# --- rule 6: stale human claims ----------------------------------------------------------
run_sparse gc44
eq "GC44 human claim idle 73h: one ping when pinged_at is null, none when set; never released" \
  '["ping gc44-unpinged claimed->claimed"]' "$(moves)"
eq "GC44 ping reason keeps the v0.1.4 STALE-CLAIM-PING text" true \
  "$(jq '.[0].reason | startswith("STALE-CLAIM-PING: this claim has been inactive for 72h")' "$tmp/out")"
run_sparse gc44 '.now += 30 * 24 * 3600'
eq "GC44 a month later: still one ping, still no reclaim" \
  '["ping gc44-unpinged claimed->claimed","ping gc44-recent claimed->claimed"]' "$(moves)"

# --- rule 7: epics done -------------------------------------------------------------------
run_sparse gc45
eq "GC45 epic with done + cancelled (checklist-only) children -> done; drifted-blocked epic -> done" \
  '["transition 1 ready->done","transition 4 blocked->done"]' "$(moves)"
eq "GC45 the checklist-only child's own epic stays null" 'null' \
  "$(jq -c -L "$fx" 'include "expand"; full_input | .nodes[] | select(.id == "3") | .epic' "$fx/gc45.json")"
run_sparse gc45 '.nodes |= map(select(.id != "3"))'
eq "GC45 control: without the checklist-only child epic 1 still has one done child" \
  '["transition 1 ready->done","transition 4 blocked->done"]' "$(moves)"
run_sparse gc45 '.nodes |= map(if .id == "3" then .status = "ready" else . end)'
eq "GC45 an open checklist-only child keeps epic 1 open" \
  '["transition 4 blocked->done"]' "$(moves)"
# Cascade: the open child's PR merges -> child done -> epic 5 done, same pass.
run_sparse gc45 '.prs[0].state = "merged"'
eq "GC45 merged PR closes the last child, then its epic, in one pass" \
  '["transition 9 in-review->done","transition 1 ready->done","transition 4 blocked->done","transition 5 ready->done"]' \
  "$(moves)"
# An epic of epics closes once its child epics do (rule 7 repeats).
run_sparse gc45 '.nodes += [{id: "10", kind: "epic", size: null, checklist: ["1", "4"]}] | .nodes |= map(full_node)'
eq "GC45 epic of epics closes in the same pass" \
  '["transition 1 ready->done","transition 4 blocked->done","transition 10 ready->done"]' "$(moves)"

# GC69 epic guard: rule 4's ready/blocked drift repair is for task/promote nodes.
# An open agent PR carrying an epic's id must not send the epic to in-review,
# where rule 7 could never close it.
epic_pr='.prs += [.prs[0] | .number = 95 | .task_id = "5" | .url = "https://forge.example/pr/95"]'
run_sparse gc45 "$epic_pr"
eq "GC69 open agent PR on a ready epic -> no in-review record (epic 5 stays open)" \
  '["transition 1 ready->done","transition 4 blocked->done"]' "$(moves)"
eq "GC69 the epic guard is a filter, not a skipped record" '' "$(cat "$tmp/err")"
run_sparse gc45 "$epic_pr | .prs[0].state = \"merged\""
eq "GC69 the epic with an open PR still closes when its last child merges (rule 7)" \
  '["transition 9 in-review->done","transition 1 ready->done","transition 4 blocked->done","transition 5 ready->done"]' \
  "$(moves)"

# --- GC68: external nodes get no record of any rule ------------------------------------------
# Externals: a (done, child of epic e), b (open, child of epic f), d (cancelled),
# x (open, with an open agent PR: rule 4), y (open, with a merged agent PR into
# its target: rule 3). Only their dependents and epics move: t (dep a done)
# unblocks, u (dep b open) blocks, v (dep d cancelled) stays blocked; epic e
# (children: done external a + done task c) completes, epic f (open external
# child b) does not.
run_sparse gc68
eq "GC68 externals get no record; their dependents and epics do" \
  '["transition gc68-e ready->done","transition gc68-t blocked->ready","transition gc68-u ready->blocked"]' \
  "$(moves)"
eq "GC68 an open external with no deps gets no blocked -> ready record" '[]' \
  "$(jq -c '[.[] | select(.id == "gc68-b" or .id == "gc68-x" or .id == "gc68-y")]' "$tmp/out")"
stderr_has "GC68 a cancelled external dep warns like any cancelled dep (GC2)" \
  "warn: gc68-v: blocked on cancelled dep gc68-d"
eq "GC68 the only warning is the cancelled dep (no skipped record, no unknown dep)" \
  'warn: gc68-v: blocked on cancelled dep gc68-d' "$(cat "$tmp/err")"
# Every rule 1-7 trigger an external could match, on one board: none fires.
run_sparse gc68 '.nodes = [.nodes[] | select(.kind == "external")]'
eq "GC68 a board of externals only -> no records, no warnings" '[]|' "$(moves)|$(cat "$tmp/err")"

# --- rule 5 on closed nodes (issue #72), and GC65 ----------------------------------------------
# A closed node's leftover agent claim (claim:agent + assignee on a closed
# issue) is not a stale claim: rule 5 skips it, so it yields no record and no
# per-tick "skipped reclaim" warning. The open claimed node is still released.
run_sparse gc65
eq "rule 5: a done node's stale agent claim -> no record (the claimed node's is applied)" \
  '["transition gc65-blocked blocked->ready","reclaim gc65-claimed claimed->ready"]' "$(moves)"
eq "rule 5: a done node's stale agent claim -> no warning" '' "$(cat "$tmp/err")"
run_sparse gc65 '.nodes[0].status = "cancelled"'
eq "rule 5: a cancelled node's stale agent claim -> no record, no warning" \
  '["transition gc65-blocked blocked->ready","reclaim gc65-claimed claimed->ready"]|' "$(moves)|$(cat "$tmp/err")"
# GC65: a record the table rejects is a warning and is skipped; the other
# records stand. No rule now emits one for a well-formed board (rule 5 no
# longer reaches closed nodes), so the guard is driven through _offer directly.
# offer <records-json>: offer each record to a pass state over the gc65 board.
offer() {
  jq -c -L "$lib" -L "$fx" --argjson recs "$1" 'include "expand"; include "node"; include "graph";
    include "reconcile";
    full_input | .nodes | map(validate_node)
    | {order: map(.id), idx: index_by_id, touched: {}, records: [], warnings: []}
    | reduce $recs[] as $r (.; _offer($r)) | {records, warnings}' "$fx/gc65.json"
}
offer '[{"op":"reclaim","id":"gc65-done","from":"done","to":"ready","reason":"r"},
        {"op":"reclaim","id":"gc65-claimed","from":"claimed","to":"ready","reason":"r"}]' >"$tmp/offer"
eq "GC65 the rejected record is skipped, the other record is applied" \
  '["gc65-claimed"]' "$(jq -c '.records | map(.id)' "$tmp/offer")"
eq "GC65 the rejected record is a warning" \
  '["skipped reclaim gc65-done: illegal transition \"gc65-done\": done -> ready by reconcile (r)"]' \
  "$(jq -c '.warnings' "$tmp/offer")"
# Record validation accepts a rule-3 record's `pr` and keeps it.
offer '[{"op":"transition","id":"gc65-claimed","from":"claimed","to":"done","reason":"PR #7 merged into main","pr":7}]' >"$tmp/offer"
eq "GC65 validation accepts a record with pr and keeps it" '[7]|[]' \
  "$(jq -c '.records | map(.pr)' "$tmp/offer")|$(jq -c '.warnings' "$tmp/offer")"

# --- input validation ----------------------------------------------------------------------
if jq -c -L "$lib" -L "$fx" 'include "expand"; include "reconcile";
     full_input | .nodes[0].status = "open" | reconcile_plan' "$fx/gc65.json" >/dev/null 2>&1; then
  fail "malformed node rejected" "accepted"
else pass "malformed node rejected"; fi
if jq -c -L "$lib" -L "$fx" 'include "expand"; include "reconcile";
     full_input | .prs = [{number: 1}] | reconcile_plan' "$fx/gc65.json" >/dev/null 2>&1; then
  fail "malformed PR rejected" "accepted"
else pass "malformed PR rejected"; fi
if jq -c -L "$lib" -L "$fx" 'include "expand"; include "reconcile";
     full_input | .now = "2027-01-01T00:00:00Z" | reconcile_plan' "$fx/gc65.json" >/dev/null 2>&1; then
  fail "non-numeric now rejected" "accepted"
else pass "non-numeric now rejected"; fi

# --- transitions.jq: the amended §5 rows reconcile depends on ------------------------------------
# <kind> <from> <to> <actor> <legal: 0|1>
while read -r kind from to actor want; do
  [ -n "$kind" ] || continue
  got=$(jq -n -L "$lib" --arg k "$kind" --arg f "$from" --arg t "$to" --arg a "$actor" \
    'include "transitions"; {id: "x", kind: $k, status: $f}
     | if transition_error($t; $a) == null then 1 else 0 end')
  eq "transition $kind $from -> $to by $actor is $( [ "$want" = 1 ] && echo legal || echo illegal)" "$want" "$got"
done <<'EOF'
task ready in-review reconcile 1
task blocked in-review reconcile 1
promote ready in-review reconcile 1
task ready in-review agent 0
task ready in-review human 0
task approved in-review reconcile 1
task approved in-review agent 0
task approved in-review human 0
task in-review changes-requested reconcile 1
task approved changes-requested reconcile 1
task in-review changes-requested agent 1
task approved changes-requested agent 0
task approved changes-requested human 0
task approved changes-requested promote 0
task claimed changes-requested reconcile 0
task in-review approved reconcile 1
task in-review approved agent 1
task in-review approved human 0
task in-review approved promote 0
task claimed approved reconcile 0
task changes-requested approved reconcile 0
task ready approved reconcile 0
promote in-review approved promote 0
task ready changes-requested reconcile 0
task approved in-review promote 0
promote approved in-review promote 0
promote blocked in-review reconcile 1
epic ready in-review reconcile 0
external blocked in-review reconcile 0
external blocked ready reconcile 0
external blocked done reconcile 0
epic blocked in-review reconcile 0
task blocked done reconcile 1
task ready done reconcile 1
promote ready done reconcile 1
epic ready done reconcile 1
epic blocked done reconcile 1
epic in-review done reconcile 1
epic ready done agent 0
epic ready done human 0
task ready done agent 0
task done done reconcile 0
task cancelled done reconcile 0
task in-review ready reconcile 1
task changes-requested ready reconcile 1
task approved ready reconcile 1
task ready ready reconcile 1
promote in-review ready reconcile 1
task in-review ready agent 0
task approved ready human 0
task blocked ready agent 0
task done ready reconcile 0
EOF
eq "the kind-guarded rows: drift repair (task/promote), epic completion (epic)" \
  '[{"from":["ready","blocked"],"to":"in-review","kinds":["task","promote"]},{"from":["ready"],"to":"done","kinds":["epic"]}]' \
  "$(jq -c -n -L "$lib" 'include "transitions"; [transitions[] | select(.kinds) | {from, to, kinds}]')"
eq "the stale-reclaim rows: claimed (plus claimant release) and every later open status or ready" \
  '[["claimed"],["approved","changes-requested","in-review","ready"]]' \
  "$(jq -c -n -L "$lib" 'include "transitions";
      [transitions[] | select(.to == "ready" and any(.actors[]; . == "reconcile") and (.from != ["blocked"])) | .from | sort]')"
eq "the request-changes-at-head row: in-review | approved -> changes-requested, reconcile only (GC78)" \
  '[{"from":["in-review","approved"],"to":"changes-requested","actors":["reconcile"]}]|[["agent"],["reconcile"]]' \
  "$(jq -c -n -L "$lib" 'include "transitions";
      [transitions[] | select(.to == "changes-requested" and any(.from[]; . == "approved")) | {from, to, actors}]')|$(jq -c -n -L "$lib" 'include "transitions";
      [transitions[] | select(.to == "changes-requested") | .actors] | sort')"
eq "the approve-at-head row: in-review -> approved, reconcile only, beside the reviewer's own row (GC79)" \
  '[["agent"],["reconcile"]]|[["in-review"],["in-review"]]' \
  "$(jq -c -n -L "$lib" 'include "transitions";
      [transitions[] | select(.to == "approved") | .actors] | sort')|$(jq -c -n -L "$lib" 'include "transitions";
      [transitions[] | select(.to == "approved") | .from]')"
eq "the review-at-head row: approved -> in-review, reconcile only (GC77)" \
  '[{"from":["approved"],"to":"in-review","actors":["reconcile"]}]' \
  "$(jq -c -n -L "$lib" 'include "transitions";
      [transitions[] | select(.to == "in-review" and any(.from[]; . == "approved")) | {from, to, actors}]')"
eq "the merged-PR row covers every open status" \
  '["approved","blocked","changes-requested","claimed","in-review","ready"]' \
  "$(jq -c -n -L "$lib" 'include "transitions";
      [transitions[] | select(.to == "done" and .kinds == null and (.when | test("GC42")))][0].from | sort')"

if [ "$fails" -ne 0 ]; then
  echo "reconcile tests FAILED" >&2
  exit 1
fi
echo "reconcile tests passed"
