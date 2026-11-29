# reconcile.jq — repair the status cache from ground truth
# (docs/delivery_graph_spec.md §5 `reconcile.jq`; shapes §4.1, §4.2).
#
# Input: {nodes, prs, now}
#   nodes — every node (§4.1), validated with validate_node.
#   prs   — the open PRs plus the PRs merged since the oldest open node was
#           created (§6.2, §6.3), validated with validate_pr.
#   now   — epoch seconds (the caller passes the wall clock, so fixtures are
#           deterministic).
# Output of reconcile_plan: {records, warnings}
#   records  — [{op, id, from, to, reason}], in application order. op is
#              "transition" (a status move), "reclaim" (release a stale agent
#              claim; to = "ready"), "ping" (comment on a stale human claim;
#              from = to, no status change) or "flag" (set needs_human and
#              comment why; from = to, no status change). `reason` is the text
#              the backend posts or prints: a RECLAIMED / STALE-CLAIM-PING
#              reason keeps the v0.1.4 comment text verbatim, and a flag's
#              reason starts REVIEW-NEEDS-HUMAN:. A rule-3 record also carries
#              `pr` (the merged PR's number, the one its reason names), so a
#              backend need not parse it out of the reason.
#   warnings — [string]: rule 8 diagnostics, plus one line per record that the
#              transition table rejected (GC65). Never mutations.
# `reconcile_plan` outputs both as data; the caller prints each warning as a
# "warn: …" line on stderr (graph.sh does) and applies the records. Printing is
# left to the shell because jq's `stderr` builtin is not portable: jq 1.6
# JSON-encodes its input, 1.7+ writes it raw.
#
# Rules (§5), evaluated in this order against a working copy of the board that
# each accepted record updates, so one pass settles a cascade (a merged PR's
# task goes done, its epic completes, a dependent unblocks: GC25):
#   3. an agent PR, state merged, task_id X (X open), base == X's target branch
#      (a promote node's promotion PR targets promote_to, §9), its number not in
#      X.applied_prs -> X done (GC42). A PR already applied is skipped, so a
#      human reopen is never overridden (GC72).
#   7. an open epic with >= 1 child (graph.jq children: backlinks + checklist),
#      every child done or cancelled -> done (GC45). Repeated until no epic
#      changes, so an epic of epics closes in the same pass.
#   4. claimed, or ready/blocked on a task/promote node, + an open agent PR with
#      its task_id -> in-review (GC43; ready/blocked are status drift, GC69;
#      an epic is left to rules 1/2/7). Runs before rules 1 and 2, so a
#      drifted node is never shuffled between ready and blocked first: an open
#      PR outranks the deps.
#  10. an in-review or approved task + an open agent PR with its task_id
#      whose verdict_at_head is request-changes -> changes-requested (GC78):
#      the latest verdict at the PR's current head asks for changes, and the
#      reviewer's own transition was not made (in-review) or is not legal
#      (approved), so the tick's patch rule takes the PR next. The reason
#      names the PR and its head (`PR #N has a request-changes verdict at its
#      head <sha7>`). With several such PRs the lowest number names the
#      record. From approved, only reconcile may make this move
#      (transitions.jq). Runs before rule 9, so such a node is not sent to
#      in-review first.
#  11. an in-review task + at least one open agent PR with its task_id, every
#      one of them with approved_at_head true -> approved (GC79): the latest
#      verdict at the PR's current head is an approve, and the reviewer's own
#      transition was not made, so the tick's merge rule (or a human) takes
#      the PR next instead of the node waiting forever. The reason names the
#      PR and its head (`PR #N has an approve verdict at its head <sha7>`;
#      with several PRs the lowest number). One PR of the task without an
#      approve at its head stops the move: rule 9 would send the node straight
#      back. needs_human does not stop it (the tick still takes no action on
#      such a node). From in-review, reconcile and the reviewing agent may
#      make this move (transitions.jq).
#   9. an approved task + an open agent PR with its task_id whose
#      approved_at_head is false -> in-review (GC77): no approve verdict
#      covers what would merge. The reason names the PR, its head and the
#      actual cause: `PR #N head moved to <sha7> since its approval` when the
#      PR's latest approval names another head (approved_head_sha: a push,
#      or the loop's own rebase action; an approve at the current head that
#      was dismissed or revoked is still the latest approval), else `PR #N
#      has no approve verdict at its current head <sha7>` (an approval recorded with no
#      verdict, or an approve there that a later comment verdict superseded
#      or that was dismissed or revoked). The node is then in-review, where
#      the tick's review rule reviews a head with no verdict standing at it
#      (none, or only a dismissed or revoked one: never left waiting, never
#      escalated; tick-plan.jq, GC78), and rule 12 escalates a head whose
#      latest verdict is a comment on the next pass. With several
#      such PRs the lowest number names the record. Only reconcile may make
#      this move (transitions.jq).
#  12. an in-review task, not needs_human, + an open agent PR with its task_id
#      whose verdict_at_head is comment -> one "flag" record (GC80): a comment
#      verdict decides nothing, and reviewing that head again would only add
#      another, on every tick, without bound. The backend sets needs_human
#      and posts the reason on the node (`REVIEW-NEEDS-HUMAN: PR #N has only a
#      comment verdict at its head <sha7>…`; with several such PRs the lowest
#      number). The flag is the guard, so the node is flagged once: the next
#      pass plans nothing for it. A human settles it with an approve or
#      request-changes verdict at that head (rules 11 and 10 then record it)
#      or a new head, and clears the flag; clearing the flag alone flags the
#      node again. A head with no verdict, or only a dismissed or revoked
#      one, is not rule 12's: the tick reviews it.
#   1. blocked -> ready when deps_done and not needs_human (GC4).
#   2. ready -> blocked when not deps_done.
#   5. agent claim on an open node, no open PR for the node, now - updated_at
#      > 4h, not needs_human -> reclaim to ready (GC24), from claimed or any
#      later open status, or from ready itself (claim drift), so a claim whose
#      PR closed unmerged is released, not warned about forever (GC73). A
#      done/cancelled node's leftover claim is never a release: it gets no
#      record and no warning. Among open statuses the table is the judge
#      (GC65).
#   6. human claim on an open node, now - updated_at > 72h, pinged_at null ->
#      one ping; human claims are never released (GC44).
#   8. warnings: `blocked on cancelled dep`, `unknown dep` (open nodes), and
#      `cycle: a → … → a`, one per strongly connected component, naming the
#      SCC's members when the cycle misses some (graph.jq cycle_text).
# Rules 1-7 and 9-12 act on task, epic and promote nodes only (_subjects; rules
# 9-12 on tasks only): an `external` node (§4.1) gets no record of any rule, filtered
# here rather than left for the transition table to reject, so a board with
# externals prints no "skipped" warnings. Externals still count as deps
# (satisfied only when done) and as epic children (rule 7), since both read the
# whole board.
# A node gets at most one record per pass: the first rule that fires wins.
# Every transition/reclaim record is validated with transitions.jq (actor
# reconcile) before it is accepted (a ping or flag record moves nothing, so the
# table has no say); a rejected one becomes a warning and is
# skipped, and the other records stand (GC65). Timestamps go through graph.jq
# iso_epoch, which normalizes fractions and ±hh:mm offsets. Pure: no I/O.
#
# Usage: jq -L scripts/lib 'include "reconcile"; reconcile_plan' input.json
include "node";
include "pr";
include "graph";
include "transitions";

def stale_agent_seconds: 4 * 3600;
def stale_human_seconds: 72 * 3600;

def reclaim_reason: "RECLAIMED: agent claim was idle >4h with no open PR; task is ready again.";
def ping_reason: "STALE-CLAIM-PING: this claim has been inactive for 72h — still on it? (Human claims are never auto-reclaimed.)";

# review_flag_marker — the prefix of a rule-12 flag reason, and so of the
# comment the backend posts: a script-written marker, never task contract.
def review_flag_marker: "REVIEW-NEEDS-HUMAN:";

# _merge_base — input: a node. The branch its merged PR must target.
def _merge_base: if .kind == "promote" then .promote_to else .target_branch end;

# _offer($rec) — input: the pass state {nodes, idx, touched, records,
# warnings}. Accept $rec when its node has no record yet this pass and the
# table allows the move (ping and flag records move nothing, so they skip the
# table); an accepted record updates the working copy.
def _offer($rec):
  if .touched[$rec.id] then .
  else
    .idx[$rec.id] as $node
    | (if $rec.op == "ping" or $rec.op == "flag" then null
       else $node | transition_error($rec.to; "reconcile") end) as $err
    | if $err != null then
        .warnings += ["skipped \($rec.op) \($rec.id): \($err) (\($rec.reason))"]
      else
        .records += [$rec]
        | .touched[$rec.id] = true
        | .idx[$rec.id].status = $rec.to
        | if $rec.op == "reclaim" then .idx[$rec.id].claim = null
          elif $rec.op == "flag" then .idx[$rec.id].needs_human = true
          else . end
      end
  end;

# _offer_all(f) — offer every record f yields; f sees the state as it stood
# before this batch (one rule's matches are independent of each other).
def _offer_all(f): reduce f as $rec (.; _offer($rec));

# _nodes — the working copy as a node array, in input order.
def _nodes: .idx as $idx | .order | map($idx[.]);

# _is_subject — input: a node. Rules 1-7 and 9-12 act on it (§5: task, epic, promote).
def _is_subject: .kind == "task" or .kind == "epic" or .kind == "promote";

# _subjects — the working copy's rule 1-7 and 9-12 subjects, as a stream, in input order.
def _subjects: _nodes[] | select(_is_subject);

def _rec($op; $to; $reason): {op: $op, id, from: .status, to: $to, reason: $reason};

# _rule3 — §5 rule 3 is existential: *an* agent PR merged into the node's merge
# base closes it. The base and `applied_prs` are checked per PR before grouping,
# so a newer merge elsewhere (a cherry-pick into main) cannot hide the qualifying
# one, and an applied PR never re-closes a reopened node (GC72); among the
# qualifying PRs the newest names the record.
def _rule3($prs):
  _offer_all(
    .idx as $idx
    | $prs
    | map(select(.agent and .state == "merged" and .task_id != null
                 and $idx[.task_id] != null
                 and .base == ($idx[.task_id] | _merge_base)
                 and (.number as $n | any($idx[.task_id].applied_prs[]; . == $n) | not)))
    | group_by(.task_id)[]
    | max_by(.number) as $pr
    | $idx[$pr.task_id]
    | select(_is_subject and is_open)
    | _rec("transition"; "done"; "PR #\($pr.number) merged into \($pr.base)")
    | .pr = $pr.number);

def _rule7:
  until(
    ._epics_done;
    (.records | length) as $before
    | _offer_all(
        _nodes as $all
        | $all[]
        | select(.kind == "epic" and is_open)
        | .id as $e
        | ($all | children($e)) as $kids
        | select(($kids | length) > 0
                 and all($kids[]; .status == "done" or .status == "cancelled"))
        | _rec("transition"; "done";
               "epic fully delivered: all \($kids | length) children are done or cancelled"))
    | ._epics_done = ((.records | length) == $before))
  | del(._epics_done);

# _rules_1_and_2 — rules 1 and 2 (blocked <-> ready on the deps), one batch.
def _rules_1_and_2:
  _offer_all(
    .idx as $idx
    | _subjects
    | if .status == "blocked" and deps_done($idx) and (.needs_human | not) then
        _rec("transition"; "ready"; "every dep is done")
      elif .status == "ready" and (deps_done($idx) | not) then
        _rec("transition"; "blocked"; "a dep is not done")
      else empty end);

def _rule4($open):
  _offer_all(
    _subjects
    # ready/blocked drift is a task/promote repair only: an epic sent to
    # in-review could never be closed by rule 7 (epic rows allow ready -> done).
    | select(.status == "claimed"
             or ((.status == "ready" or .status == "blocked")
                 and (.kind == "task" or .kind == "promote")))
    | .id as $id
    | first($open[] | select(.agent and .task_id == $id)) as $pr
    | _rec("transition"; "in-review"; "open PR #\($pr.number)"));

# _rule10 — the latest verdict at the PR's current head is a request-changes
# (§4.2 `verdict_at_head`) but the node never left in-review, or is approved (an
# approve the request-changes superseded): reconcile makes the move the
# reviewer did not, or may not, make, so tick-plan's patch rule takes the PR.
def _rule10($open):
  _offer_all(
    _subjects
    | select(.kind == "task" and (.status == "in-review" or .status == "approved"))
    | .id as $id
    | ([$open[] | select(.agent and .task_id == $id and .verdict_at_head == "request-changes")]
       | min_by(.number)) as $pr
    | select($pr != null)
    | _rec("transition"; "changes-requested";
           "PR #\($pr.number) has a request-changes verdict at its head \($pr.head_sha[0:7])"));

# _rule11 — the approve-side twin of rule 10: the latest verdict at the PR's
# current head is an approve (§4.2 `approved_at_head`) but the node never left
# in-review. Every open agent PR of the task must be approved at its head: with
# one that is not, rule 9 would send the approved node back on the next pass.
def _rule11($open):
  _offer_all(
    _subjects
    | select(.kind == "task" and .status == "in-review")
    | .id as $id
    | [$open[] | select(.agent and .task_id == $id)] as $prs
    | select(($prs | length) > 0 and all($prs[]; .approved_at_head))
    | ($prs | min_by(.number)) as $pr
    | _rec("transition"; "approved";
           "PR #\($pr.number) has an approve verdict at its head \($pr.head_sha[0:7])"));

# _rule9 — an approval covers one head. `approved_at_head` (§4.2) is false once
# no approve verdict stands at the PR's head, so the approved node goes back to
# in-review, where tick-plan's review rule reviews a head with no verdict
# standing at it and rule 12 escalates one whose latest verdict is a comment. The head
# moved only when the latest approval names another one (approved_head_sha, §4.2:
# a dismissed or revoked approve at the head is still the latest approval).
def _rule9($open):
  _offer_all(
    _subjects
    | select(.kind == "task" and .status == "approved")
    | .id as $id
    | ([$open[] | select(.agent and .task_id == $id and (.approved_at_head | not))]
       | min_by(.number)) as $pr
    | select($pr != null)
    | $pr.head_sha[0:7] as $at
    | _rec("transition"; "in-review";
           if $pr.approved_head_sha != null
              and ($pr.approved_head_sha | ascii_downcase) != ($pr.head_sha | ascii_downcase)
           then "PR #\($pr.number) head moved to \($at) since its approval"
           else "PR #\($pr.number) has no approve verdict at its current head \($at)" end));

# _rule12 — the latest verdict at the PR's current head is a comment (§4.2
# `verdict_at_head`): it settles nothing, and another review of the same head
# would only add another. One flag record hands the node to a human;
# needs_human is the guard that makes it once.
def _rule12($open):
  _offer_all(
    _subjects
    | select(.kind == "task" and .status == "in-review" and (.needs_human | not))
    | .id as $id
    | ([$open[] | select(.agent and .task_id == $id and .verdict_at_head == "comment")]
       | min_by(.number)) as $pr
    | select($pr != null)
    | _rec("flag"; .status;
           "\(review_flag_marker) PR #\($pr.number) has only a comment verdict at its head \($pr.head_sha[0:7]). A comment verdict decides nothing, so the loop does not review that head again: post an approve or request-changes verdict at it, or push a new head, then clear needs-human."));

def _rule5($open; $now):
  _offer_all(
    _subjects
    | select(.claim != null and .claim.by == "agent" and is_open
             and (.needs_human | not)
             and ($now - (.updated_at | iso_epoch)) > stale_agent_seconds)
    | .id as $id
    | select(any($open[]; .task_id == $id) | not)
    | _rec("reclaim"; "ready"; reclaim_reason));

def _rule6($now):
  _offer_all(
    _subjects
    | select(.claim != null and .claim.by == "human" and is_open
             and .pinged_at == null
             and ($now - (.updated_at | iso_epoch)) > stale_human_seconds)
    | _rec("ping"; .status; ping_reason));

def _rule8:
  _nodes as $all
  | .idx as $idx
  | .warnings += [
      ($all[] | select(is_open) | .id as $id | .deps[].id
       | if $idx[.] == null then "\($id): unknown dep \(.)"
         elif $idx[.].status == "cancelled" then "\($id): blocked on cancelled dep \(.)"
         else empty end),
      ($all | cycle_text(" → ") | "cycle: \(.)") ];

def reconcile_plan:
  if (.now | type) != "number" then error("reconcile: `now` must be epoch seconds (got \(.now | tojson))")
  else . end
  | (.nodes | map(validate_node)) as $nodes
  | (.prs | map(validate_pr)) as $prs
  | ($prs | map(select(.state == "open"))) as $open
  | .now as $now
  | {order: ($nodes | map(.id)), idx: ($nodes | index_by_id),
     touched: {}, records: [], warnings: []}
  | _rule3($prs) | _rule7 | _rule4($open) | _rule10($open) | _rule11($open) | _rule9($open)
  | _rule12($open) | _rules_1_and_2 | _rule5($open; $now)
  | _rule6($now) | _rule8
  | {records, warnings};

