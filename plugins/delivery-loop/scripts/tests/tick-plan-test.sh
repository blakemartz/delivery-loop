#!/usr/bin/env bash
# Tests for lib/tick-plan.jq and tick-plan.sh (docs/delivery_graph_spec.md §5
# `tick-plan.jq`, §9): golden cases GC12–GC20, GC39 (plan assertion), GC62, GC70,
# GC78 (issue #115: the latest verdict at a head wins; reconcile rule 10 hands a
# request-changes head to the patch rule), GC79 and GC80 (issue #122: reconcile
# rule 11 records a standing approve, so the head merges; a comment verdict at
# an in-review head is never reviewed again and waits on a human),
# GC81 (issue #128: a verdict by an untrusted author is no verdict, so its head
# is still reviewed and never merged),
# GC77 (issue #102: review at head; its rebase -> reconcile -> review chain runs
# lib/reconcile.jq between two plans),
# the inert `external` node kind (§4.1/§5) and the `tick-plan.sh` part of GC59 (§12; §17 row A6, hardened by issue #47).
#
# Offline. The plan cases run tick_plan over the sparse fixtures in
# fixtures/tick-plan/ (expand.jq fills in the §4.1/§4.2 defaults). The script
# cases run a copy of the scripts directory in a throwaway git repo, with
# graph.sh and forge.sh replaced by stubs that log every call and answer from
# fixtures, so the host repo's .claude/delivery.conf never leaks in.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lib="$here/../lib"
fx="$here/fixtures/tick-plan"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/dl-tick-plan-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

fails=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1" >&2; shift; for l in "$@"; do echo "        $l" >&2; done; fails=1; }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want: $2" "got:  $3"; fi; }

# plan <fixture> [jq filter on the plan] [jq filter on the sparse input]:
# the plan for a fixture, projected, as compact JSON.
plan() {
  jq -c -L "$lib" -L "$fx" "include \"expand\"; include \"tick-plan\";
    ${3:-.} | full_input | tick_plan | ${2:-.}" "$fx/$1.json"
}
# acts <fixture> [input filter]: the actions as "<action> <pr|id>" strings.
acts() { plan "$1" '[.actions[] | "\(.action) \(.pr // .id)"]' "${2:-.}"; }
# waits_for <name> <fixture> <substring> [input filter]: some waiting line
# contains <substring>. The lines are captured first: under pipefail, a
# `grep -q` that exits at its first match can fail the pipeline (jq is killed
# by SIGPIPE while still writing).
waits_for() {
  local lines
  lines=$(plan "$2" '.waiting[]' "${4:-.}")
  if grep -qF -- "$3" <<<"$lines"; then pass "$1"
  else fail "$1" "no waiting line contains: $3" "waiting: $(plan "$2" .waiting "${4:-.}")"; fi
}

# --- GC81: an untrusted verdict is no verdict (§4.2) ----------------------------
# The PR is normalized by the github adapter from a verdict comment at its
# head, so the case runs the trust rule and the plan together. Whoever may
# comment can write that comment: with an untrusted author the plan must still
# review the head, and never merge it, --auto-merge included.
bk="$here/../backends"
TH=aaaaaaa000000000000000000000000000000000
# trust_plan <VERDICT> <association> <node status> [flags json]: the plan's
# actions and waiting lines for one task whose agent PR carries that comment.
trust_plan() {
  local flags="${4:-}"
  [ -n "$flags" ] || flags='{}'
  jq -c -L "$lib" -L "$fx" -L "$bk" --arg v "$1" --arg a "$2" --arg st "$3" --argjson flags "$flags" --arg h "$TH" '
    include "expand"; include "tick-plan"; include "forge-github";
    ({number: 5, url: "u", state: "OPEN", headRefName: "h", baseRefName: "main", headRefOid: $h,
      mergeStateStatus: "CLEAN", statusCheckRollup: [], body: "Delivery-Task: t-trust",
      labels: [{name: "agent-authored"}], reviews: [], author: {login: "a"},
      comments: [{body: "## Adversarial review — verdict: \($v)\n\nReviewed-Head: \($h)", author: {login: "x"},
                  authorAssociation: $a, createdAt: "2026-01-01T00:00:00Z"}]} | gh_pr("local")) as $pr
    | {flags: $flags, nodes: [{id: "t-trust", status: $st}], prs: []} | full_input | .prs = [$pr]
    | tick_plan | [[.actions[] | "\(.action) \(.pr // .id): \(.reason // "")"], .waiting]' <<<null
}
eq "GC81 an untrusted APPROVE at an in-review head -> still review, no verdict" \
  '[["review 5: in review, no verdict at head aaaaaaa"],["no ready tasks"]]' "$(trust_plan APPROVE NONE in-review)"
eq "GC81 an untrusted REQUEST_CHANGES at an in-review head -> still review, no verdict" \
  '[["review 5: in review, no verdict at head aaaaaaa"],["no ready tasks"]]' "$(trust_plan REQUEST_CHANGES NONE in-review)"
eq "GC81 --auto-merge: an untrusted APPROVE is reviewed, never merged" \
  '["review 5: in review, no verdict at head aaaaaaa"]' "$(trust_plan APPROVE NONE in-review '{"auto_merge": true}' | jq -c '.[0]')"
eq "GC81 --auto-merge: an approved node whose only approve at the head is untrusted is never merged" \
  '[]' "$(trust_plan APPROVE NONE approved '{"auto_merge": true}' | jq -c '.[0] | map(select(startswith("merge")))')"
eq "GC81 control: a trusted APPROVE at an in-review head is not reviewed again" \
  '[]' "$(trust_plan APPROVE MEMBER in-review | jq -c '.[0]')"
eq "GC81 control --auto-merge: an approved node with a trusted APPROVE at its head merges" \
  '["merge 5"]' "$(trust_plan APPROVE MEMBER approved '{"auto_merge": true}' | jq -c '.[0] | map(split(":")[0])')"

# --- priority rules ---------------------------------------------------------------
eq "GC12 serial: changes-requested + review-pending + ready -> [patch]" \
  '["patch 1"]' "$(acts gc12)"
waits_for "GC12 the deferred review is named in waiting" gc12 "review PR #2"

eq "GC13 parallel 3: patch + starts for a and b, second a skipped" \
  '["patch 7","start t-a1","start t-b1"]' "$(acts gc13)"
waits_for "GC13 the skipped a task waits on its module lock" gc13 "t-a2 waits for module a on main"
eq "GC13 each PR in at most one action" true \
  "$(plan gc13 '[.actions[].pr // empty] | length == (unique | length)')"
# A PR's node has one status, so even a board where every PR could match a
# rule yields one action per PR.
eq "GC13 one action per PR across every rule (misc board)" true \
  "$(plan misc '[.actions[].pr // empty] | length == (unique | length)')"

eq "GC14 cap reached, counting an approved-unmerged PR -> no start" '[]' "$(acts gc14)"
waits_for "GC14 waiting names the cap" gc14 "start capped: 2 in flight of cap 2"
eq "GC14 parallel 2, same board -> still no start" '[]' "$(acts gc14 '.flags.parallel = 2')"
eq "GC14 control: without the approved PR the start fills the slot" '["start t-ready"]' \
  "$(acts gc14 '.prs = [] | .nodes |= map(select(.id != "t-approved"))')"

eq "GC15 --auto-merge: merge A, merge C, rebase B" \
  '["merge 11","merge 13","rebase 12"]' "$(acts gc15)"
eq "GC15 merge actions carry the judged head sha" \
  '["aaaaaaa000000000000000000000000000000000","ccccccc000000000000000000000000000000000"]' \
  "$(plan gc15 '[.actions[] | select(.action == "merge") | .sha]')"
eq "GC15 without --auto-merge: only the rebase" '["rebase 12"]' \
  "$(acts gc15 '.flags.auto_merge = false')"
waits_for "GC15 without --auto-merge, approved+clean PRs await a human" gc15 \
  "PR #11 (t-a) is approved: awaiting a human merge" '.flags.auto_merge = false'
eq "merge refused on pending/failure checks, blocked/unknown mergeability (GC57)" '[]' \
  "$(acts gc15 '.prs = [{number: 1, task_id: "t-a", checks: "pending"},
                         {number: 2, task_id: "t-b", checks: "failure"},
                         {number: 3, task_id: "t-c", mergeable: "blocked"},
                         {number: 4, task_id: "t-c", mergeable: "unknown"}]')"
eq "merge refused on a needs-human PR label or a needs-human node" '[]' \
  "$(acts gc15 '.prs = [{number: 1, task_id: "t-a", labels: ["agent-authored", "needs-human"]},
                         {number: 3, task_id: "t-c"}]
                | .nodes |= map(if .id == "t-c" then .needs_human = true else . end)')"

eq "GC16 approved+conflicting at patch_iteration 3 -> no rebase" '[]' "$(acts gc16)"
waits_for "GC16 the PR is listed in waiting" gc16 \
  "PR #21 (t-capped) is approved but conflicting at patch iteration 3/3"
eq "GC16 control: at patch_iteration 2 it is rebased" '["rebase 21"]' \
  "$(acts gc16 '.prs[0].patch_iteration = 2')"

# GC77 (issues #102, #111): an approved task's PR merges, or is rebased, only
# while an approve verdict names its head. t-moved's head moved past its
# approval, and t-rc's head carries only a request-changes verdict: no merge.
eq "GC77 --auto-merge: the PR approved at its head merges; the moved head and the request-changes head do not" \
  '["merge 83","rebase 82"]' "$(acts gc77)"
waits_for "GC77 a head with only a request-changes verdict is listed in waiting, never merged" gc77 \
  "PR #84 (t-rc) is approved, but no approve verdict stands at its head 4c4c4c4: awaiting reconcile"
eq "GC77 a request-changes head that conflicts is not rebased either" '["merge 83","rebase 82"]' \
  "$(acts gc77 '.prs[3].mergeable = "conflicting"')"
eq "GC77 control: an approve verdict at that head -> it merges" '["merge 83","merge 84","rebase 82"]' \
  "$(acts gc77 '.prs[3] |= (.approved_at_head = true | .verdict_at_head = "approve" | .approved_head_sha = .head_sha)')"
waits_for "GC77 the moved head is listed in waiting" gc77 \
  "PR #81 (t-moved) is approved, but no approve verdict stands at its head d4c5c18: awaiting reconcile"
waits_for "GC77 without --auto-merge it is not offered to a human as approved either" gc77 \
  "PR #81 (t-moved) is approved, but no approve verdict stands at its head d4c5c18: awaiting reconcile" '.flags = {}'
eq "GC77 without --auto-merge: one 'awaiting a human merge' line, for the reviewed PR" \
  '["PR #83 (t-ok) is approved: awaiting a human merge (mergeable=clean, checks=success)"]' \
  "$(plan gc77 '[.waiting[] | select(test("awaiting a human merge"))]' '.flags = {}')"
eq "GC77 approved + conflicting at an unreviewed head: no rebase, it waits for the re-review" \
  '["merge 83","rebase 82"]|true' \
  "$(acts gc77 '.prs[0].mergeable = "conflicting"')|$(plan gc77 \
     'any(.waiting[]; . == "PR #81 (t-moved) is approved, but no approve verdict stands at its head d4c5c18: awaiting reconcile")' \
     '.prs[0].mergeable = "conflicting"')"
# The rebase chain. Tick 1 rebases #82 (above). The rebase pushed a new head:
# clean, but no verdict covers it.
rebased='.prs[1] |= (.head_sha = "eeeeeee000000000000000000000000000000000"
                     | .mergeable = "clean" | .reviewed_at_head = false
                     | .approved_at_head = false
                     | .approved_head_sha = "2af79da000000000000000000000000000000000")'
eq "GC77 after the rebase pushed a new head: no merge of #82 even before reconcile ran" \
  '["merge 83"]' "$(acts gc77 "$rebased")"
# Tick 2: reconcile first (rules 10 and 9), then the plan over the repaired board.
recs=$(jq -c -L "$lib" -L "$fx" "include \"expand\"; include \"reconcile\";
  $rebased | full_input | reconcile_plan | .records" "$fx/gc77.json")
eq "GC77 tick 2 reconcile: the rebased and the moved task go back to in-review; the request-changes head goes to changes-requested (GC78)" \
  '["t-rc approved->changes-requested: PR #84 has a request-changes verdict at its head 4c4c4c4","t-moved approved->in-review: PR #81 head moved to d4c5c18 since its approval","t-rebase approved->in-review: PR #82 head moved to eeeeeee since its approval"]' \
  "$(jq -c 'map("\(.id) \(.from)->\(.to): \(.reason)")' <<<"$recs")"
# reconciled: the sparse input with the records applied to its nodes.
reconciled="$rebased | (\$recs | map({key: .id, value: .to}) | from_entries) as \$to
            | .nodes |= map(.status = (\$to[.id] // .status))"
tick2() {
  jq -c -L "$lib" -L "$fx" --argjson recs "$recs" "include \"expand\"; include \"tick-plan\";
    $reconciled | ${2:-.} | full_input | tick_plan | $1" "$fx/gc77.json"
}
eq "GC77 tick 2 plan: the new head is reviewed before any merge of it; the request-changes head is patched" \
  '["merge 83","patch 84","review 81","review 82"]' \
  "$(tick2 '[.actions[] | "\(.action) \(.pr // .id)"]' '.flags.parallel = 3')"
eq "GC77 the review action is at the new head" '"in review, no verdict at head eeeeeee"' \
  "$(tick2 '.actions[] | select(.pr == 82) | .reason' '.flags.parallel = 3')"
eq "GC78 tick 2 plan: the request-changes head is not reviewed twice and waits for nothing" \
  '[]|[]' \
  "$(tick2 '[.actions[] | select(.pr == 84 and .action == "review")]' '.flags.parallel = 3')|$(tick2 \
       '[.waiting[] | select(test("#84"))]' '.flags.parallel = 3')"
# Tick 3: the reviewer approved the new head; only now does #82 merge, at that head.
eq "GC77 tick 3: approved at the new head -> merged at the new head" \
  '["eeeeeee000000000000000000000000000000000"]' \
  "$(tick2 '[.actions[] | select(.action == "merge" and .pr == 82) | .sha]' \
       '.nodes[1].status = "approved" | .prs[1].reviewed_at_head = true
        | .prs[1].approved_at_head = true | .prs[1].approved_head_sha = .prs[1].head_sha')"

# GC78 (issue #115): the latest verdict naming a head is the verdict at that
# head. #91 was approved and then got a request-changes at the same head, #92 an
# approve and then a comment verdict there: neither is approved at its head, so
# neither merges nor is rebased. #93 is the stall: a request-changes at the head
# of an in-review node whose reviewer never made the transition. #95's approve
# was revoked (gitlab) or dismissed (github, gitea): the voided verdict still
# carries the trailer (`reviewed_at_head` true), but no verdict stands at the
# head (`verdict_at_head` null).
eq "GC78 --auto-merge: approve-then-request-changes at one head is never proposed for merge" \
  '["merge 94"]' "$(acts gc78 '.flags.parallel = 3')"
eq "GC78 nor rebased when it conflicts" '["merge 94"]' \
  "$(acts gc78 '.flags.parallel = 3 | .prs[0].mergeable = "conflicting" | .prs[1].mergeable = "conflicting"')"
waits_for "GC78 the superseded approval is listed in waiting" gc78 \
  "PR #91 (t-same) is approved, but no approve verdict stands at its head 5a5e5a5: awaiting reconcile"
waits_for "GC78 without --auto-merge it is not offered to a human as approved either" gc78 \
  "PR #91 (t-same) is approved, but no approve verdict stands at its head 5a5e5a5: awaiting reconcile" '.flags = {}'
eq "GC78 without --auto-merge: one 'awaiting a human merge' line, for the PR approved at its head" \
  '["PR #94 (t-ok) is approved: awaiting a human merge (mergeable=clean, checks=success)"]' \
  "$(plan gc78 '[.waiting[] | select(test("awaiting a human merge"))]' '.flags = {}')"
# Reconcile (rule 10, then rule 9), then the plan over the repaired board.
recs78=$(jq -c -L "$lib" -L "$fx" 'include "expand"; include "reconcile";
  full_input | reconcile_plan | .records' "$fx/gc78.json")
waits_for "GC78 the revoked approval is listed in waiting, never merged" gc78 \
  "PR #95 (t-revoked) is approved, but no approve verdict stands at its head d0d0d0d: awaiting reconcile"
eq "GC78 reconcile: both request-changes heads go to changes-requested; the comment head and the revoked head back to in-review" \
  '["t-same approved->changes-requested: PR #91 has a request-changes verdict at its head 5a5e5a5","t-stall in-review->changes-requested: PR #93 has a request-changes verdict at its head 57a1157","t-comment approved->in-review: PR #92 has no approve verdict at its current head c0c0c0c","t-revoked approved->in-review: PR #95 has no approve verdict at its current head d0d0d0d"]' \
  "$(jq -c 'map("\(.id) \(.from)->\(.to): \(.reason)")' <<<"$recs78")"
# plan78 <plan filter> [input filter]: the plan over gc78 with those records applied.
plan78() {
  jq -c -L "$lib" -L "$fx" --argjson recs "$recs78" "include \"expand\"; include \"tick-plan\";
    (\$recs | map({key: .id, value: .to}) | from_entries) as \$to
    | .nodes |= map(.status = (\$to[.id] // .status)) | .flags.parallel = 4
    | ${2:-.} | full_input | tick_plan | $1" "$fx/gc78.json"
}
eq "GC78 the following plan emits patch for both request-changes heads, and still no merge of either" \
  '["merge 94","patch 91","patch 93"]' \
  "$(plan78 '[.actions[] | select(.action != "review") | "\(.action) \(.pr // .id)"]')"
# No stall after rule 9 either: an in-review head with no verdict standing at
# it is reviewed again, whatever trailer it carries. The comment head is not
# (GC80): it waits on a human.
eq "GC78 the following plan reviews the revoked head again, and not the comment head" \
  '["review 95: in review, no standing verdict at head d0d0d0d"]' \
  "$(plan78 '[.actions[] | select(.action == "review") | "\(.action) \(.pr): \(.reason)"]')"
eq "GC78 the revoked head neither waits for a verdict transition nor is escalated" '[]' \
  "$(plan78 '[.waiting[] | select(test("#95|t-revoked"))]')"
eq "GC80 the comment head waits on a human" \
  '["PR #92 (t-comment) has only a comment verdict at its head c0c0c0c: awaiting a human (reconcile flags it needs-human)"]' \
  "$(plan78 '[.waiting[] | select(test("#92|t-comment"))]')"
eq "GC78 GC80 a second reconcile pass plans nothing for the revoked head (the review is the tick's move) and flags the comment head" \
  '["flag t-comment in-review->in-review"]' \
  "$(jq -c -L "$lib" -L "$fx" --argjson recs "$recs78" 'include "expand"; include "reconcile";
       ($recs | map({key: .id, value: .to}) | from_entries) as $to
       | .nodes |= map(.status = ($to[.id] // .status))
       | full_input | reconcile_plan | .records | map("\(.op) \(.id) \(.from)->\(.to)")' "$fx/gc78.json")"
# Controls: a standing approve or request-changes at an in-review head is not
# reviewed twice; it waits for its node to move.
eq "GC78 control: an in-review head with a standing approve waits for its transition, unreviewed" \
  '[]|["PR #95 (t-revoked) is reviewed at head d0d0d0d: awaiting its verdict transition"]' \
  "$(plan78 '[.actions[] | select(.pr == 95)]' '.prs[4] |= (.approved_at_head = true | .verdict_at_head = "approve" | .approved_head_sha = .head_sha)')|$(plan78 \
       '[.waiting[] | select(test("#95"))]' '.prs[4] |= (.approved_at_head = true | .verdict_at_head = "approve" | .approved_head_sha = .head_sha)')"
eq "GC78 control: an in-review head with a standing request-changes is not reviewed (reconcile rule 10 moves it)" \
  '[]|["PR #95 (t-revoked) is reviewed at head d0d0d0d: awaiting its verdict transition"]' \
  "$(plan78 '[.actions[] | select(.pr == 95)]' '.prs[4].verdict_at_head = "request-changes"')|$(plan78 \
       '[.waiting[] | select(test("#95"))]' '.prs[4].verdict_at_head = "request-changes"')"
eq "GC78 a needs-human node is still never reviewed" '[]' \
  "$(plan78 '[.actions[] | select(.pr == 95)]' '.nodes[3].needs_human = true')"

# after <fixture> <plan filter> [input filter]: the plan over a fixture once the
# records of one reconcile pass over it are applied (a move sets the status, a
# flag sets needs_human). recs <fixture> [input filter]: that pass's records,
# as "<op> <id> <from>-><to>" strings.
recs() {
  jq -c -L "$lib" -L "$fx" "include \"expand\"; include \"reconcile\";
    ${2:-.} | full_input | reconcile_plan | .records | map(\"\(.op) \(.id) \(.from)->\(.to)\")" "$fx/$1.json"
}
reconciled='(full_input | del(.flags) | reconcile_plan | .records
             | map({key: .id, value: {to, flag: (.op == "flag")}}) | from_entries) as $r
            | .nodes |= map($r[.id] as $x | if $x == null then .
                            else .status = $x.to | if $x.flag then .needs_human = true else . end end)'
after() {
  jq -c -L "$lib" -L "$fx" "include \"expand\"; include \"reconcile\"; include \"tick-plan\";
    ${3:-.} | $reconciled | full_input | tick_plan | $2" "$fx/$1.json"
}

# GC79 (issue #122): #101 is the approve-side stall: an approve verdict stands
# at the head of an in-review node whose reviewer never made the transition.
# The plan only waits on it; reconcile rule 11 records the approval, and the
# following plan merges it under --auto-merge (or offers it to a human).
eq "GC79 before reconcile: the in-review head with a standing approve is neither merged nor reviewed" \
  '["merge 102"]' "$(acts gc79)"
waits_for "GC79 it waits for its verdict transition" gc79 \
  "PR #101 (t-stall) is reviewed at head a99409e: awaiting its verdict transition"
eq "GC79 reconcile records the standing approve" '["transition t-stall in-review->approved"]' "$(recs gc79)"
eq "GC79 the following plan proposes merge under --auto-merge, at the approved head" \
  '["merge 101 a99409e000000000000000000000000000000000","merge 102 abcdef0123456789abcdef0123456789abcdef01"]' \
  "$(after gc79 '[.actions[] | "\(.action) \(.pr) \(.sha)"]')"
eq "GC79 without --auto-merge it is offered to a human as approved" \
  '["PR #101 (t-stall) is approved: awaiting a human merge (mergeable=clean, checks=success)"]' \
  "$(after gc79 '[.waiting[] | select(test("#101"))]' '.flags = {}')"
eq "GC79 no waiting line for it is left under --auto-merge" '[]' \
  "$(after gc79 '[.waiting[] | select(test("#101|t-stall"))]')"

# GC80 (issue #122): #111's latest verdict at its head is a comment. It is not
# reviewed again, before or after reconcile flags its node needs-human, and it
# is listed as waiting on a human. #112 (no verdict), #113 (its only verdict
# dismissed) and #114 (an approval revoked: approved -> in-review by rule 9)
# are reviewed as before.
eq "GC80 before reconcile: the comment head is not reviewed; the heads with no standing verdict are" \
  '["review 112: in review, no verdict at head 0000112","review 113: in review, no standing verdict at head 0000113"]' \
  "$(plan gc80 '[.actions[] | "\(.action) \(.pr): \(.reason)"]')"
eq "GC80 before reconcile: it waits on a human" \
  '["PR #111 (t-comment) has only a comment verdict at its head c0ffee0: awaiting a human (reconcile flags it needs-human)"]' \
  "$(plan gc80 '[.waiting[] | select(test("#111|t-comment"))]')"
eq "GC80 reconcile flags the comment head once and sends the revoked approval back to in-review" \
  '["transition t-revoked approved->in-review","flag t-comment in-review->in-review"]' "$(recs gc80)"
eq "GC80 the following plan never emits review for the comment head; the no-verdict, dismissed and revoked heads are reviewed" \
  '["review 112: in review, no verdict at head 0000112","review 113: in review, no standing verdict at head 0000113","review 114: in review, no standing verdict at head 0000114"]' \
  "$(after gc80 '[.actions[] | "\(.action) \(.pr): \(.reason)"]')"
eq "GC80 the flagged node is listed as waiting on a human, once" '["t-comment needs-human"]' \
  "$(after gc80 '[.waiting[] | select(test("#111|t-comment"))]')"
eq "GC80 a second reconcile pass plans nothing" '[]' \
  "$(recs gc80 '.nodes[0].needs_human = true | .nodes[3].status = "in-review"')"
eq "GC80 serial mode, the comment head alone on the board: no action at all" '[]' \
  "$(acts gc80 '.flags = {} | .nodes |= .[0:1] | .prs |= .[0:1]')"

eq "GC18 same module, different target_branch -> both started" \
  '["start t-main","start t-rel"]' "$(acts gc18)"
eq "GC18 control: same module and target -> one start" '["start t-main"]' \
  "$(acts gc18 '.nodes[1].target_branch = "main"')"
eq "module lock: an in-flight PR on (main, m) blocks a start on (main, m) only" \
  '["start t-rel"]' \
  "$(acts gc18 '.nodes += [{id: "t-busy", module: "m", status: "in-review"}]
                | .prs = [{number: 9, task_id: "t-busy", reviewed_at_head: true, approved_at_head: true}]')"
eq "module lock: no-module tasks are exempt" '["start t-main","start t-rel"]' \
  "$(acts gc18 '.nodes |= map(.module = null | .target_branch = "main")')"

eq "GC19 promote node with every epic done -> [promote p]" '["promote p"]' "$(acts gc19)"
eq "GC19 same with needs_human -> no promote action" '[]' \
  "$(acts gc19 '.nodes[2].needs_human = true')"
waits_for "GC19 the needs-human promote node is listed in waiting" gc19 "p needs-human" \
  '.nodes[2].needs_human = true'
eq "promote waits while an epic is not done" '[]' "$(acts gc19 '.nodes[1].status = "in-review"')"

eq "GC20 nothing actionable -> actions []" '[]' "$(acts gc20)"
waits_for "GC20 waiting names the human merge" gc20 "PR #31 (t-dep) is approved: awaiting a human merge"
waits_for "GC20 waiting names the empty queue" gc20 "no ready tasks"
waits_for "GC20 waiting names the blocked task" gc20 "1 task(s) blocked on deps"
eq "GC20 empty board -> actions [], waiting [no ready tasks]" '[[],["no ready tasks"]]' \
  "$(plan gc20 '[.actions, .waiting]' '.nodes = [] | .prs = []')"

eq "GC39 --auto-merge, open promotion PR clean+success -> no merge action" '[]' "$(acts gc39)"
waits_for "GC39 the promotion PR awaits a human merge" gc39 "promotion PR #41 (p) awaits a human merge"

eq "GC62 changes-requested at patch_iteration 3 -> patch emitted" '["patch 62"]' "$(acts gc62)"
eq "GC62 patch reason names the escalation" true \
  "$(plan gc62 '.actions[0].reason | test("3/3: patch-task escalates")')"

# --- GC70 hardening: no duplicate starts or merges, base check ----------------------------
# A claim-less, module-less node whose agent PR is still open (status drifted to
# ready) is in ready.jq's set, but must not be started: that would spawn a
# duplicate implementation. No module lock protects it.
eq "GC70 claim-less, module-less node with an open agent PR -> no start (the free task starts)" \
  '["start t-free"]' "$(acts gc70-start)"
waits_for "GC70 the PR-held node is named in waiting" gc70-start \
  "t-drift is not started: it has an open agent PR (#70)"
eq "GC70 serial: the PR-held top task is skipped, the next ready task starts" \
  '["start t-free"]' "$(acts gc70-start '.flags = {}')"
eq "GC70 control: without the PR the drifted node is started" \
  '["start t-drift","start t-free"]' "$(acts gc70-start '.prs = []')"
# Any status: an in-review node whose claim a human cleared is reviewed, not started.
eq "GC70 claim cleared on an in-review node -> review, no start" \
  '["review 70","start t-free"]' \
  "$(jq -c -L "$lib" -L "$fx" 'include "expand"; include "tick-plan";
      full_input | .nodes[0] |= (.status = "in-review" | .claim = null)
      | tick_plan | [.actions[] | "\(.action) \(.pr // .id)"]' "$fx/gc70-start.json")"

eq "GC70 two approved clean PRs for one task -> one merge (lowest PR); base mismatch -> none" \
  '["merge 71","merge 74"]' "$(acts gc70-merge)"
waits_for "GC70 the duplicate approved PR waits for a human" gc70-merge \
  "PR #72 (t-dup) is approved too, but PR #71 merges for the task"
waits_for "GC70 the off-base PR waits for a human" gc70-merge \
  "PR #73 (t-base) is approved but targets main, not the node's target release/x"
eq "GC70 control: with the base fixed, the off-base PR merges" \
  '["merge 71","merge 73","merge 74"]' "$(acts gc70-merge '.prs[2].base = "release/x"')"

# §5 output contract: `waiting` is [string] on every board (GC70's duplicate-merge
# line once leaked an object). Checked across every tick-plan fixture, with and
# without --auto-merge, so a new waiting source can't break the contract.
for f in "$fx"/*.json; do
  name="$(basename "$f" .json)"
  for flt in '.' '.flags.auto_merge = true' '.flags.auto_merge = false'; do
    eq "waiting is [string]: $name ($flt)" true \
      "$(plan "$name" '.waiting | type == "array" and all(type == "string")' "$flt")"
  done
done

# --- batch and mode rules -------------------------------------------------------------
eq "misc: merges, then promotes, then agent actions in priority order" \
  '["merge 50","promote p","review 55","review 56"]' "$(acts misc)"
eq "misc: non-agent, merged, needs-human and reviewed-at-head PRs produce no action" true \
  "$(plan misc '[.actions[].pr // empty] | all(. == 50 or . == 55 or . == 56)')"
waits_for "misc: a needs-human node is mentioned" misc "t-flagged needs-human"
waits_for "misc: a needs-human-labeled PR is mentioned" misc "PR #51 (t-human-pr) is labeled needs-human"
eq "serial: every merge and promote ahead of its one agent action" \
  '["merge 50","promote p","review 55"]' "$(acts misc '.flags.parallel = 1')"
eq "parallel truncates agent actions to N: three reviews at N=2 -> two, one deferred" \
  '[["review 1","review 2"],true]' \
  "$(plan gc12 '[[.actions[] | "\(.action) \(.pr)"], any(.waiting[]; test("deferred.*review PR #3"))]' \
     '.flags.parallel = 2
      | .nodes = [{id: "a", status: "in-review"}, {id: "b", status: "in-review"}, {id: "c", status: "in-review"}]
      | .prs = [{number: 1, task_id: "a"}, {number: 2, task_id: "b"}, {number: 3, task_id: "c"}]')"
eq "serial considers only the top ready task (locked top -> no start)" '[]' \
  "$(acts gc18 '.nodes[1].target_branch = "main"
                | .nodes += [{id: "t-busy", module: "m", status: "claimed"}]
                | .nodes += [{id: "t-free", created_at: "2026-01-02T00:00:00Z"}] | .flags = {}')"
eq "mode: serial by default, parallel N, clamped at 16" \
  '[{"name":"serial","n":1},{"name":"parallel","n":4},{"name":"parallel","n":16},{"name":"serial","n":1}]' \
  "$(jq -c -n -L "$lib" -L "$fx" 'include "expand"; include "tick-plan";
      [null, 4, 99, 1] | map({flags: {parallel: .}} | full_input | tick_plan | .mode)')"
eq "board counts task and promote nodes per status, every status keyed" \
  '{"blocked":0,"ready":1,"claimed":0,"in-review":0,"changes-requested":0,"approved":0,"done":0,"cancelled":0}' \
  "$(plan gc19 .board)"

# External nodes (§4.1) are inert (§5): no action (not started, their agent PRs
# are neither merged nor reviewed, even with a needs-human label), no `board`
# count, no `waiting` line. A done external satisfies t-free's dep; an open one
# keeps t-wait blocked.
eq "externals produce no actions (a done external dep frees t-free)" '["start t-free"]' \
  "$(acts externals)"
eq "externals are absent from board counts" \
  '{"blocked":1,"ready":1,"claimed":0,"in-review":0,"changes-requested":0,"approved":0,"done":0,"cancelled":0}' \
  "$(plan externals .board)"
eq "externals are absent from waiting" '["1 task(s) blocked on deps"]' "$(plan externals .waiting)"
eq "control: the same board as tasks counts and acts on them" true \
  "$(plan externals '(.board | add) > 2 and (.actions | length) > 1' \
       '.nodes |= map(if .kind == "external" then .kind = "task" | .size = "S" else . end)')"

# Inputs are validated: a malformed PR, node or flag fails fast.
for bad in '.prs[0].mergeable = "MERGEABLE"' '.nodes[0].status = "open"' '.flags.parallel = "3"'; do
  if plan gc12 . "$bad" >/dev/null 2>&1; then fail "malformed input rejected: $bad" "accepted"
  else pass "malformed input rejected: $bad"; fi
done

# --- tick-plan.sh ---------------------------------------------------------------------
# A copy of the scripts dir whose graph.sh / forge.sh are logging stubs.
repo="$tmp/repo"; sd="$tmp/scripts"
git init -q "$repo"
mkdir -p "$sd"
cp -R "$here/../lib" "$sd/lib"
cp "$here/../tick-plan.sh" "$sd/tick-plan.sh"
for seam in graph forge; do
  cat >"$sd/$seam.sh" <<EOF
#!/usr/bin/env bash
echo "$seam.sh \$*" >>"\$STUB_LOG"
cat "\$STUB_DIR/$seam.json"
EOF
done
mkdir -p "$tmp/stub"
jq -L "$fx" 'include "expand"; full_input | .nodes' "$fx/gc13.json" >"$tmp/stub/graph.json"
jq -L "$fx" 'include "expand"; full_input | .prs' "$fx/gc13.json" >"$tmp/stub/forge.json"

# run_sh [VAR=value …] -- <args…>: sets $rc, $out, $err; the stub log is reset.
run_sh() {
  local envs=""
  while [ "$1" != -- ]; do envs="$envs $1"; shift; done
  shift
  : >"$tmp/log"
  # shellcheck disable=SC2086
  (cd "$repo" && env -u GRAPH_BACKEND -u FORGE -u GITLAB_TOKEN -u GITEA_TOKEN \
     STUB_LOG="$tmp/log" STUB_DIR="$tmp/stub" $envs \
     bash "$sd/tick-plan.sh" "$@" >"$tmp/out" 2>"$tmp/err") && rc=0 || rc=$?
  out=$(cat "$tmp/out"); err=$(cat "$tmp/err")
}

run_sh -- --parallel 3
eq "tick-plan.sh reads graph.sh list and forge.sh pr-list --state open" \
  "$(printf 'graph.sh list\nforge.sh pr-list --state open')" "$(cat "$tmp/log")"
eq "tick-plan.sh prints the tick_plan of what the seams return (GC13 board)" \
  "$(jq -c -L "$lib" -L "$fx" 'include "expand"; include "tick-plan"; full_input | tick_plan' "$fx/gc13.json")" \
  "$(jq -c . <<<"$out")"

# GC17: --parallel parsing. Each line: <args> → <mode name> <n>.
while IFS='|' read -r args want; do
  [ -n "$want" ] || continue
  # shellcheck disable=SC2086
  run_sh -- $args
  eq "GC17 tick-plan.sh ${args:-(no flags)} -> $want" "$want" \
    "$(jq -r '"\(.mode.name) \(.mode.n)"' <<<"$out" 2>/dev/null || echo "rc=$rc $err")"
done <<'EOF'
|serial 1
--parallel|parallel 3
--parallel x|parallel 3
--parallel 20|parallel 16
--parallel 1|serial 1
--parallel 0|serial 1
--parallel -2|serial 1
--parallel 2.5|parallel 3
--parallel 08|parallel 8
--parallel 99999999999999999999|parallel 16
--parallel=5|parallel 5
--parallel --auto-merge|parallel 3
--auto-merge --parallel 4|parallel 4
EOF

jq '.[0].status = "approved"' "$tmp/stub/graph.json" >"$tmp/g" && mv "$tmp/g" "$tmp/stub/graph.json"
jq '.[0].mergeable = "clean" | .[0].checks = "success" | .[0].reviewed_at_head = true
    | .[0].approved_at_head = true | .[0].verdict_at_head = "approve"
    | .[0].approved_head_sha = .[0].head_sha' "$tmp/stub/forge.json" >"$tmp/f" \
  && mv "$tmp/f" "$tmp/stub/forge.json"
run_sh -- --parallel --auto-merge
eq "tick-plan.sh --auto-merge enables merge actions" '"merge"' "$(jq -c '.actions[0].action' <<<"$out")"
run_sh -- --parallel
eq "tick-plan.sh without --auto-merge emits no merge" '[]' \
  "$(jq -c '[.actions[] | select(.action == "merge")]' <<<"$out")"

run_sh -- --bogus
eq "tick-plan.sh unknown flag -> exit 2" 2 "$rc"
eq "tick-plan.sh unknown flag makes no seam call" "" "$(cat "$tmp/log")"

# GC59 (tick-plan.sh part): an invalid config exits 1 before any seam call.
for envs in "FORGE=gitlab GRAPH_BACKEND=local" "GRAPH_BACKEND=github FORGE=gitlab GITLAB_TOKEN=x" \
            "GRAPH_BACKEND=sqlite"; do
  # shellcheck disable=SC2086
  run_sh $envs -- --parallel 3
  eq "GC59 $envs: tick-plan.sh exits 1" 1 "$rc"
  eq "GC59 $envs: no graph/forge call (stub log empty)" "" "$(cat "$tmp/log")"
  case "$err" in
    *config:*) pass "GC59 $envs: stderr carries the config error" ;;
    *) fail "GC59 $envs: stderr carries the config error" "got: $err" ;;
  esac
done

if [ "$fails" -ne 0 ]; then
  echo "tick-plan tests FAILED" >&2
  exit 1
fi
echo "tick-plan tests passed"
