# Delivery Graph & Portability Spec (delivery-loop v0.2)

> **Spec-graph position.** Sub-spec of the plugin's design spec
> (`plugins/delivery-loop/docs/agentic_delivery_spec.md`, "the design spec"). It
> amends §5 (state machine), §6 (loop protocol), §7 (queue mechanics) and §8
> (concurrency), and adds new sections §15–§18 to the design spec (see §16 here).
> Prerequisite of the v0.3 "gates & learning" spec (§15 here).
>
> **Research basis (2026-11-06/08).** Two practitioner articles (@hanakoxbt, "Loops
> and Graphs", 2026-08-23; @beamnxw, "Harness vs Loop vs Graph Engineering",
> 2026-07-25). Prior art: StrongDM Attractor (DOT pipelines with typed nodes and
> per-node checkpoints), Beads/Gas Town (agent-native work graph, leases, bisecting
> merge queue), OpenAI Symphony (tracker-driven runs, per-issue workpad), Cursor's
> scaling write-ups (flat locks failed; planner/worker handoffs worked), Stripe
> "blueprints" (deterministic nodes mixed with agent nodes). Literature: LLMCompiler
> (deterministic DAG dispatch), MAST (failure taxonomy), MASS (prompts beat topology),
> CooperBench / "Passes Alone, Fails Together" (implicit coupling causes integration
> failures). The research notes live outside this repo; claims this spec relies on
> are restated where they are used.
>
> **Operator decisions, confirmed 2026-11-08.**
> 1. There must be a queue/graph backend that does **not** depend on GitHub and works
>    locally. Its only remote state is PRs plus their reviews and comments.
> 2. Local store = **one JSON file per epic + an append-only `events.jsonl`, behind a
>    single `mkdir` lock**, in the clone's shared git dir. Not SQLite.
> 3. The local backend is **single-machine** in v0.2. Cross-machine sync is deferred
>    (§15).
> 4. PRs go through a **forge seam**: GitHub (`gh`), GitLab and Gitea (`curl` + `jq`
>    REST) in v0.2.
> 5. **Merge targets are configurable.** Task PRs merge to a plan's target branch
>    (feature / develop / qa / release) and are promoted onward, not merged straight
>    to `main`.
> 6. **Two releases.** v0.2 = graph & portability (this spec). v0.3 = gates &
>    learning (§15).
> 7. **This spec's own work dogfoods #5.** Everything merges to `release/0.2.0`,
>    which is tested before one promotion PR to `main` (§14).
>
> **Code anchors (origin/main @ c08e6ff, v0.1.4).**
> - `scripts/task-queue.sh`: ready set, `--fix` reconcile, epic auto-close.
> - `scripts/claim-task.sh` + `lib/claim-winner.jq`, `lib/orphan-claims.jq`,
>   `lib/claim-ledger.jq`: the Lamport claim.
> - `scripts/task-worktree.sh`: forks from `origin/$BASE_BRANCH`.
> - `scripts/lib/config.sh`: `_DL_VARS`.
> - `skills/delivery-tick/SKILL.md`: tick priority and batching, currently in prose.
> - `scripts/check.sh` (repo root): hard-codes the two test files.

## 1. Purpose

Make the work graph a first-class, **backend-independent** part of the loop. Today
the loop's state *is* GitHub Issues. Edges are `Depends-on:` text, status is labels,
and the tick's planning is prose the orchestrator model interprets. After v0.2:

- **Policy is code, computed once.** The ready predicate, legal transitions,
  reconciliation and the tick's action plan are pure `jq` over a **normalized node
  shape** (§4). Every backend feeds that one implementation, which is how "remote and
  local stay aligned" is enforced: by construction, plus a parity test (GC26).
- **Storage is swappable.** `GRAPH_BACKEND=github` keeps today's behavior, upgraded
  to GitHub's native blocked-by links and sub-issues. `GRAPH_BACKEND=local` keeps the
  graph in JSON on the machine, with no issue tracker.
- **PRs are forge-agnostic.** `FORGE=github|gitlab|gitea`.
- **Merge targets are explicit.** A plan names its `target_branch` and `promote_to`.
  Promotion is itself a node in the graph.
- **The graph is authored as a reviewed file.** `decompose` writes a checked-in plan
  file. `plan.sh lint` / `render` / `apply` turn it into nodes in whichever backend is
  configured.

## 2. Scope and non-goals

**In v0.2:**
- normalized shapes;
- the policy core (`ready.jq`, `transitions.jq`, `reconcile.jq`, `tick-plan.jq`);
- the `graph.sh` contract with `github` and `local` backends;
- the `forge.sh` contract with `github`, `gitlab` and `gitea` adapters;
- plan files (schema, lint, render, apply);
- target branches and promotion nodes;
- skill migration to the two seams;
- the engine defects found in review (GC2, GC10, GC33);
- docs and the version bump.

**Not in v0.2 (do not decompose).** Everything in §15: cross-machine sync for the local
backend, write-scope checks, gate-tamper guard, risk lanes, structured verdicts,
re-plan edge, lessons ledger, metrics, stacked PRs, multi-hop promotion, a "no-forge"
local mode, and new node kinds beyond `task | epic | promote | external`.

**Behavior parity is a hard requirement.** With default config (`GRAPH_BACKEND=github`,
`FORGE=github`, no plan target), these are unchanged from v0.1.4:
- the ready set and its ordering;
- claim semantics, including the `CLAIM` / `CLAIM-WITHDRAWN` / `RECLAIMED` /
  `STALE-CLAIM-PING` comment prefixes;
- the tick's choice of action, including auto-merge treating "no checks" as green
  (GC15);
- the staleness windows (4h agent / 72h human);
- the patch budget (3);
- the `task-queue.sh` output format (GC61).

**The complete list of intentional exceptions:**
1. A dep closed as not-planned/duplicate no longer satisfies readiness (GC2).
2. Fetch ceilings fail loudly instead of truncating (GC10).
3. PR linkage uses the `Delivery-Task:` trailer, not a `#N` regex (GC33, GC46).
4. A merged PR closes its issue even when it merged into a non-default branch
   (GC42). GitHub's closing keywords only fire on the default branch.
5. Reconcile repairs `claimed → in-review` when an open PR exists (GC43). v0.1.4
   relied on the implementer's own label edit.
6. An issue labelled both `task` and `epic` is a `task` node only (§4.1 `kind`
   precedence). v0.1.4 listed it as a task **and** counted it as an epic, so a
   closed child could mark it started and reorder the ready set. v0.2 never treats
   it as an epic: not for the started-epic flag, not for epic completion (GC71).
7. A `Depends-on:` line names edges only when the keyword starts the line (#77).
   v0.1.4 matched `Depends-on:` anywhere on a line, so a criterion that quoted
   the convention (``- [ ] verify `Depends-on: #1` handling``) blocked its task.
   Still counted: optional indentation, then one list bullet (`-`/`*`/`+`, or
   an ordered `1.` / `1)`), then an optional `**` bold opener, then
   `Depends-on:` (bold may close before or after the colon: `**Depends-on:**
   #3`, `**Depends-on**: #3`). No longer counted, so such a task can become
   ready where v0.1.4 kept it blocked: a mention after other text on the line
   (prose, a checklist item `- [ ] …` or `1. [ ] …`, a code span), and a
   blockquote line (`> Depends-on: #5`, usually quoted from elsewhere). The
   same line rule applies to `Part of epic #E` for `migrate`.
8. One `children(epic)` set serves both the started-epic flag and epic
   completion (§4.1, §5 rule 7). v0.1.4 used two sets: the broad `[Ee]pic #E`
   body match (plus the checklist) for *started*, but only `Part of epic #E`
   (plus the checklist) for *auto-close*. So "parity with v0.1.4" holds for the
   started flag, not for completion: an open unlabelled issue that says
   `Epic #9` but not `Part of epic #9` (an `external` child) now keeps #9 from
   auto-closing, where v0.1.4 would have closed it. It errs safe, and the ready
   set is unaffected.
9. Merged-PR closing (rule 3) acts only on **agent** PRs, one task per PR (the
   §4.3 linkage). v0.1.4's H0 step closed *every* issue named by a closing
   keyword in *any* merged PR into a non-default `BASE_BRANCH`. Human PRs into
   the *default* branch are unaffected (GitHub closes those natively). A human
   PR into a non-default base that `Closes` delivery tasks no longer closes
   them: close them by hand, or label the PR `agent-authored`.
10. `claim-task.sh` on a `needs-human` issue labelled `status:ready` with no
    assignee: v0.1.4 claimed it (exit 0); v0.2 refuses (exit 1, nothing
    written) through the `graph.sh claim` policy pre-check. Safer, consistent
    with v0.1.4's "never auto-claimable" rule for `needs-human`, and unreachable
    from `next-task`, which only claims from the ready set.
11. A **newer** merged PR closes a reopened task (GC72). v0.1.4 stopped at any
    `AUTO-CLOSE: PR #` marker on the issue, whichever PR it named.

**Parity notes** (not behavior exceptions, but observable differences): reclaiming
a stale agent claim now clears every `status:*` label (v0.1.4 left `status:ready`
set), and the wording of the `fix:` lines `task-queue.sh --fix` prints changed;
their prefix and stream (stderr) are preserved.

## 3. Architecture

```
            skills (judgment: decompose, implement, review, patch)
                 │ call only ▼
  ┌──────────────┴───────────────────────────────────────────────┐
  │ graph.sh  (ready | show | list | claim | release | transition │
  │            | comment | reconcile | create | link | migrate)    │──► lib/*.jq policy core
  │ forge.sh  (pr-create | pr-view | pr-list | pr-review | …)      │    (pure, unit-tested)
  │ tick-plan.sh · plan.sh · promote.sh · task-worktree.sh         │
  └──────┬──────────────────────────────┬────────────────────────┘
         ▼                              ▼
  backends/graph-github.sh       backends/forge-github.sh   (gh)
  backends/graph-local.sh        backends/forge-gitlab.sh   (curl+jq)
                                 backends/forge-gitea.sh    (curl+jq)
```

**Layering rules (normative):**

1. **Backends store; they do not decide.** A graph backend implements only the
   storage primitives in §6.1. It never computes readiness, ordering, staleness or
   legality. The dispatcher `graph.sh` loads the backend's normalized nodes and
   applies `lib/*.jq`.
2. **Forge adapters translate; they do not decide.** An adapter maps one forge's API
   onto the normalized PR shape (§4.2) and the operations in §7.1. Eligibility rules,
   such as auto-merge, live in `tick-plan.jq`.
3. **Skills never call `gh issue`/`gh pr`, `glab`, `tea` or `curl` directly.** They
   call `graph.sh` and `forge.sh`, via `${CLAUDE_PLUGIN_ROOT}/scripts/…`. Exceptions
   are repo bootstrap in `init` and read-only diagnostics.
4. **Compatibility wrappers stay.** `task-queue.sh` and `claim-task.sh` keep their
   names, arguments and output format, and delegate to `graph.sh ready` /
   `graph.sh reconcile --fix` / `graph.sh claim`.
5. **Valid combinations.** `GRAPH_BACKEND=github` requires `FORGE=github`, since
   issues and PRs must share a host. `GRAPH_BACKEND=local` works with any forge.
   Validation is §11.

## 4. Normalized shapes (domain model)

### 4.1 Node

Every backend's `list`/`show` emits nodes of exactly this shape. `lib/node.jq`
provides `validate_node`, which `graph.sh` runs on every backend output (fail fast
on drift).

| Field | Type | Notes |
|---|---|---|
| `id` | string | github: the issue number as a string (`"42"`). local: a slug matching `^[a-z0-9]+(-[a-z0-9]+)*$`, ≤ 40 chars, must not contain `--`. |
| `kind` | `task` \| `epic` \| `promote` \| `external` | github: from the `task` / `epic` / `promote` labels. When an issue carries more than one, precedence is `task` > `epic` > `promote` (v0.1.4 listed every `task`-labelled issue as a task; §2 exception 6). An issue with none of them is `external` if the graph references it (§6.2), otherwise it is not a node. local: never `external`. **`external`** is a non-delivery issue the graph references, as a dep target or an epic child. It is never claimable or started (`ready.jq` admits only `kind=="task"`) and takes no transition (§5). Its `status` comes only from the issue's own `state` + `stateReason`: open → `blocked` (open, not done); closed → `done` / `cancelled` as in the `status` row. Its labels are ignored: `module`, `size`, `claim`, `pinged_at`, `promote_to` and `plan_ref` are null, `checklist` and `deps` are `[]`, `needs_human` is false. Its `epic` is derived as for any node. |
| `title` | string | |
| `epic` | string \| null | parent epic id, used for ordering and output. github: native `parent.number`, else the legacy `[Ee]pic #E` body match. That is parity with v0.1.4, whose task `epic` came from the body only. |
| `checklist` | [string] | epic nodes only: ids from the epic's own `- [ ] #N` checklist (github). It is empty on local. `children(epic)` = nodes whose `epic` is this epic ∪ `checklist`. This is used only for the started-epic flag and epic completion, as in v0.1.4. |
| `pinged_at` | ISO-8601 \| null | when a stale-human-claim ping was last posted. github: the newest `STALE-CLAIM-PING` comment; local: the newest `comment` event with that prefix. |
| `applied_prs` | [int] | PR numbers whose merge reconcile rule 3 already applied to this node (§5), ascending, deduplicated; `[]` when none. Rule 3 skips them, so a human who reopens a closed task is never overridden (GC72). github: the number right after the prefix of every `AUTO-CLOSE: PR #<n>` comment (the comment the backend writes when it applies rule 3, B2; v0.1.4's `AUTO-CLOSE: epic …` comment names no PR). github also counts a merged PR whose GitHub closing keyword (`Closes #N`, default branch only) closed the issue: GitHub writes no `AUTO-CLOSE` comment for it. B2 MUST derive that PR from evidence that survives a reopen (`closedByPullRequestsReferences`, or the issue timeline's `ClosedEvent` closer), after verifying the source against gh and live issue data (GC75); until B2 the read path derives only the comment form. The comment list is read in full: `gh issue list` returns at most 100 comments per issue, so the backend re-reads a longer thread (GC74, §6.2). local: the same, from `comment` events whose body has that prefix (C2 appends one when it applies rule 3). Required on every node; `validate_node` rejects anything but an array of positive integers. |
| `module` | string \| null | from `module:<m>`. |
| `size` | `S` \| `M` \| `L` \| null | |
| `deps` | `[{id, via}]` | blocking edges. `via` is a string, or null for legacy edges. github: union of native `blockedBy.nodes[].number` and legacy `Depends-on:` lines, deduplicated (GC11). A `Depends-on:` line counts only when the keyword starts the line (indentation, a list bullet, ordered or not, and `**` bold allowed): a mention mid-line (prose such as a criterion quoting the convention) or in a blockquote adds no edge (§2 exception 7, §6.2 trailer block). |
| `status` | `blocked` \| `ready` \| `claimed` \| `in-review` \| `changes-requested` \| `approved` \| `done` \| `cancelled` | github: `done`/`cancelled` come from `state` + `stateReason` (`COMPLETED` → done; `NOT_PLANNED`/`DUPLICATE` → cancelled). Other statuses come from labels, a cache that reconcile repairs. |
| `needs_human` | bool | orthogonal flag (the design spec's "any → needs-human"). |
| `claim` | `{actor, run, at, by: "agent"\|"human"}` \| null | github: derived from assignee + `claim:agent` + the winning `CLAIM` comment. |
| `target_branch` | string | the plan's target. Default `BASE_BRANCH`. github: from the `Delivery-Target: <branch>` line of the body's trailer block (§6.2); a key line anywhere else in the body is prose. |
| `promote_to` | string \| null | promote nodes only. github: from the `Delivery-Promote-To: <branch>` line of the body's trailer block (§6.2), which `plan.sh apply` writes through `create` (§8.3, §9). |
| `plan_ref` | string \| null | `<plan>/<plan-task-id>`, the idempotency key for `plan.sh apply` (§8.3). github: from the `Delivery-Plan: <ref>` line of the body's trailer block (§6.2), so a human body edit cannot steal it. |
| `body` | string | markdown: Context + Acceptance criteria (the task contract). |
| `created_at`, `updated_at` | ISO-8601 | |

### 4.2 Pull request

Every forge adapter's `pr-view`/`pr-list` emits PRs of exactly this shape
(`lib/pr.jq` `validate_pr`):

| Field | Type | Notes |
|---|---|---|
| `number` | int | the PR/MR number within its repo (GitLab `iid`, not `id`). |
| `url` | string | |
| `state` | `open` \| `merged` \| `closed` | |
| `head`, `base` | string | branch names. |
| `head_sha` | string | |
| `mergeable` | `clean` \| `conflicting` \| `blocked` \| `unknown` | adapter mapping in §7.3. `unknown` is never eligible to merge. |
| `checks` | `success` \| `pending` \| `failure` \| `none` | rolled up over all required checks. |
| `task_id` | string \| null | linkage, §4.3. |
| `labels` | [string] | |
| `patch_iteration` | int | highest `Patch iteration: n/3` found in the PR comments **by trusted authors** (below); 0 if none. A comment by an untrusted author, or by one whose trust cannot be determined, is ignored, so an outsider cannot push a PR to the patch budget with a forged comment (GC81). |
| `reviewed_at_head` | bool | true when some review **or** comment **by a trusted author** (below) carries a `Reviewed-Head: <sha>` trailer equal to `head_sha`. Every verdict body ends with that trailer, whatever the form: formal review, GitLab note, or comment fallback. A comment has no commit of its own, so the trailer is the only forge-independent way to tie a verdict to a head (GC28, GC29). It says a verdict was posted at the head, whatever that verdict is and whether or not it still stands: a dismissed review's or a revoked approval's trailer counts here too. Which verdict stands there is `verdict_at_head`. |
| `approved_at_head` | bool | true when `verdict_at_head` is `approve`: the **latest** verdict naming `head_sha` is an approve (a formal approving review that is not dismissed, or a comment (a GitLab note) whose verdict heading names `APPROVE`; §7.1 `pr-reviews`). A later request-changes or comment verdict at the same head supersedes it; a plain comment carrying the trailer and an approve at an older head do not count. This is what "approved at the PR's current head" means in §5 (merge, rebase, reconcile rules 9 and 11); it implies `reviewed_at_head`, and `validate_pr` rejects a PR that has it without `reviewed_at_head`, or whose `verdict_at_head` disagrees (GC28, GC77, GC78). |
| `verdict_at_head` | `approve` \| `request-changes` \| `comment` \| null | the verdict at the head: that of the **latest** verdict **by a trusted author** (below) whose `Reviewed-Head:` trailer equals `head_sha`, or null when no such verdict names it (`backends/forge-verdict.jq`, one rule for every adapter; GC78). Only approve, request-changes and comment are verdicts: a dismissed review (github, gitea), a revoked approval (gitlab, §7.3) and a pending review are skipped, so the verdict before them stands. Latest is by the verdict's timestamp. A tie, or a verdict with no readable timestamp, never resolves in the approve's favour: at one instant request-changes outranks comment outranks approve; an undated approve is the oldest, an undated request-changes or comment the newest. Non-null implies `reviewed_at_head` (`validate_pr`). `request-changes` here is what reconcile rule 10 acts on, and `comment` what rule 12 acts on (§5). |
| `approved_head_sha` | string \| null | `head_sha` whenever `approved_at_head` is true (`validate_pr` rejects anything else), even when an approve dated later names another head (a head that returned to an earlier sha). Otherwise the head the **latest approval by a trusted author** (below) names (its `Reviewed-Head:` trailer), whether or not that approval still stands: an approve verdict, superseded or not, or one that was dismissed or revoked (a `dismissed` `pr-reviews` entry counts unless its body is headed as a request-changes or comment verdict; a dismissed formal review keeps no state of its own). So an approve at the current head that was dismissed or revoked gives `head_sha`, not an older approve's head. A tie or an undated entry resolves towards `head_sha`: a head is never reported as moved on a doubt. Null when no approval names a head. Reconcile rule 9 reads it to tell a moved head (another sha) from an approval that never covered, or no longer covers, the current head (§5). |
| `agent` | bool | the PR carries the `agent-authored` label. Only agent PRs are patched, reviewed, rebased or merged by the loop (design spec §5.2). |
| `author` | string | |

**Trusted authors (GC81).** A comment-form verdict is text: whoever may comment
on the PR can write a comment headed as an APPROVE verdict with a
`Reviewed-Head:` trailer. So a review or comment counts towards
`reviewed_at_head`, `verdict_at_head`, `approved_at_head` and
`approved_head_sha` only when its author is **trusted**, and an untrusted one is
ignored by all four exactly as if it had not been posted: it neither sets a
verdict nor supersedes a trusted one. `patch_iteration` follows the same rule,
since a `Patch iteration: n/3` comment is text too and at the budget it
escalates the PR (§5): only a trusted author's iteration comment is counted. An
author is trusted when it is the
authenticated forge account (the one the loop's reads run as; a comment-form
verdict of a single-account loop is its own) or has write access to the
repository, as far as the forge exposes that:

| Forge | Trusted author |
|---|---|
| github | `authorAssociation` is `OWNER`, `MEMBER` or `COLLABORATOR`; or the authenticated account (`viewerDidAuthor`, or its login). |
| gitlab | a project member, direct or inherited, with at least the Developer role (`access_level` >= 30) and an `active` state; or the authenticated user. |
| gitea / forgejo | a user whose repository permission is `write`, `admin` or `owner`; or the authenticated user. |

Trust **fails closed**: where an adapter cannot determine it for an entry (the
forge sent no association, the author has no id or login, the lookup was
refused), the entry is untrusted. §7.3 gives each adapter's lookup and its
limits. `pr-reviews` (§7.1) still lists every entry, each with a `trusted`
field, so an ignored verdict stays visible. The rule lives in
`backends/forge-verdict.jq`, which reads only that field; the policy core (§5)
sees the five fields above and needs no rule of its own.

### 4.3 PR ↔ task linkage

- Agent PR bodies carry a trailer line `Delivery-Task: <node id>`, on every backend.
  On the github backend they also keep `Closes #N`.
- Adapters fill `task_id` from the first of these that matches (GC46):
  1. the `Delivery-Task:` trailer;
  2. if `GRAPH_BACKEND=github`, the first `(Closes|Fixes|Resolves) #N` line;
  3. a `task/<id>--…` head branch;
  4. the legacy `task/<n>-…` head branch (numeric `n`);
  5. otherwise `null`.
- The trailer replaces v0.1.4's `#N\b` body/title regex, which falsely matched any PR
  that merely mentioned the issue (GC33).

### 4.4 Event

`graph.sh show <id> --events` prints the node, then its events, one JSON object per
line, oldest first. Every backend emits exactly these field names, in this order.
They are the local journal's (§6.3), unchanged: `ts` is the event's time and `op`
its kind, so github adds no new names and local output keeps its shape.

| Field | Type | Notes |
|---|---|---|
| `ts` | ISO-8601 | when it happened. github: the comment's `created_at`. |
| `actor` | string | who did it. github: the comment author's login (`ghost` for a deleted account). |
| `run` | string \| null | the agent run, when one was recorded. github: always null. |
| `op` | string | the event kind. github: always `comment`. local: one of the journal ops (§6.3), so it may carry kinds other than `comment`. |
| `id` | string \| null | the node id (github: the issue number as a string). |
| `from`, `to` | string \| null | a status change's before/after. github: always null (a comment is not a transition). |
| `body` | string \| null | the comment text, verbatim, or the event's payload. |

What each backend returns:
- **local**: the node's last 10 journal events (§6.3).
- **github**: the issue's whole comment thread, as `comment` events (§6.2). It is
  paginated and never silently truncated: a thread of `LIST_LIMIT` or more comments
  exits 3, as `list` does (GC10).

Events are a read-only view. A comment's text, `Delivery-*:` and `Depends-on:` lines
included, never changes the node's parsed metadata: the trailer block is read from
the body only (§6.2). The only comments that feed node fields are the documented
markers (`CLAIM`, `STALE-CLAIM-PING`, `AUTO-CLOSE: PR #<n>`, …; §4.1). Reconcile's
`REVIEW-NEEDS-HUMAN:` comment (§5 rule 12) is a script-written marker too, but
feeds no field: the `needs-human` flag it comes with is the state.

The events are read before anything is printed, so a failed read prints nothing
(exit 1, or 3 at `LIST_LIMIT`).

## 5. Policy core (`scripts/lib/`)

All of it is pure `jq`. Wall-clock time arrives as an argument (`--argjson now`), so
fixtures are deterministic. Shared graph helpers live in `lib/graph.jq` (owned by
A4) and are used by reconcile, tick-plan and plan lint:

- `index_by_id`: build an id → node lookup.
- `children(epic)`: the epic's child nodes.
- `unblocks(id)`: the number of open nodes whose `deps` contain this id.
- `cycles`: one representative cycle per non-trivial SCC (strongly connected
  component of the `deps` edges; a self-loop counts), each an id path `[a, …, a]`:
  the shortest cycle through the SCC's smallest id. Deterministic, O(V + E) via the
  Tarjan pass, and capped (`cycle_cap`) — §5 needs cycles reported, not enumerated.
  `cycle_report` adds each SCC's members and the uncapped count; `cycle_text`
  renders both for reconcile's warning and lint's error.

**`external` nodes (§4.1)** are inert references:
- They never produce actions. `ready.jq` admits only `kind=="task"`, `tick-plan.jq`
  emits no action for them, and `reconcile.jq` emits no fix record for them (its
  record rules apply to `task`, `epic` and `promote` nodes only: rules 1, 2, 3, 5
  and 6 to all three; rule 4 to all three from `claimed`, and to `task` and
  `promote` nodes from `ready`/`blocked`; rule 7 to `epic` nodes; rules 9, 10, 11
  and 12 to `task` nodes. Rule 8 only warns).
- They are excluded from `tick-plan`'s `board` counts and from `waiting`.
- As a dep, an external is satisfied iff it is `done`. An open external
  (`blocked`) or a `cancelled` one keeps the dependent blocked (GC68, GC2). That is
  v0.1.4's "any CLOSED dep satisfies", less §2 exception 1.
- They count toward `children(epic)` as v0.1.4 counted closed and open issues
  for the started flag. A `done`/`cancelled` external child makes its epic
  started, and an open one keeps the epic from completing (reconcile rule 7),
  which v0.1.4's narrower auto-close set did not always see (§2 exception 8).

**`ready.jq`.** Input: all nodes. Output: the ready set, best first, as JSON lines of
`{id, title, unblocks, size, started, epic, module, target_branch}`.

*Ready iff:*
- `kind=="task"`;
- status is not `done`/`cancelled`;
- every dep exists and has status `done`;
- `claim==null` and no human assignee;
- `size != "L"`;
- `needs_human` is false.

A dep that is `cancelled` or **unknown** never satisfies readiness (GC2, GC7).

*Ordering (parity with v0.1.4):*
1. started-epic first. An epic is started when it has ≥ 1 child whose status is
   `done` or `cancelled`; v0.1.4 counted any CLOSED child.
2. `unblocks` descending.
3. `S` before `M`.
4. `created_at` ascending (GC5).

*`task-queue.sh` wrapper output.* The wrapper re-emits each line in exactly the
v0.1.4 shape (GC61): `{number, title, unblocks, size: "S"|"M", started,
epic: <number>|null, module: "module:<m>"|"none"}`. Here `number` and `epic` are
the numeric ids, and `module` is the full label name. Callers written for v0.1.4
keep working.

**`transitions.jq`.** The complete transition table. It supersedes the design
spec's §5 table, which is amended to match (§16):

| From | To | Actor kind | When |
|---|---|---|---|
| blocked | ready | reconcile | every dep `done`, not `needs_human` |
| ready | blocked | reconcile | a dep is not `done` |
| ready | claimed | agent \| human \| promote | `claim` (promote only on `kind=="promote"` nodes) |
| claimed | ready | reconcile \| agent \| promote | stale reclaim; claimant releases (promote: red gate, GC50) |
| in-review \| changes-requested \| approved \| ready | ready | reconcile | stale agent claim, no open PR (the PR closed unmerged, or claim drift on a `ready` node): the reclaim clears the claim (reconcile rule 5, GC73). `ready → ready` is the table's only identity move. |
| claimed | in-review | agent \| reconcile \| promote | PR opened (reconcile: open PR exists, GC43; promote: promotion PR opened, GC51) |
| ready \| blocked | in-review | reconcile | `kind` task \| promote only. Status drift: an open agent PR with this `task_id` while the claim was cleared or the status relabelled (reconcile rule 4, GC69) |
| in-review | changes-requested | agent (reviewer) | verdict REQUEST_CHANGES |
| changes-requested | in-review | agent (patcher) | fixes pushed |
| in-review | approved | agent (reviewer) | verdict APPROVE |
| in-review | approved | reconcile | every open agent PR of the task has an approve as the latest verdict at its current head (`approved_at_head`), and the reviewer's own transition was not made: the merge rule, or a human, takes it (reconcile rule 11, GC79). |
| in-review \| approved | changes-requested | reconcile | the open agent PR's latest verdict at its current head is a request-changes (`verdict_at_head`), and the reviewer's own transition was not made (`in-review`) or is not legal (`approved`): the patcher takes it (reconcile rule 10, GC78). From `approved`, no other actor may make this move. |
| approved | in-review | reconcile | the open agent PR has no approve verdict at its current head (`approved_at_head` false: the head moved since its approval, or no approve verdict stands there): it is re-reviewed before any merge (reconcile rule 9, GC77). No other actor may make this move. |
| blocked \| ready \| claimed \| in-review \| changes-requested \| approved | done | reconcile | PR with this `task_id` merged into the node's `target_branch` (GC42). `claimed` covers a merge that lands before the label edit; `blocked`/`ready` cover label drift and human-driven PRs (reconcile rule 3: any open status). |
| ready | done | reconcile | `kind=="epic"` only: an open epic with ≥ 1 child, every child `done` or `cancelled` (reconcile rule 7, GC45) |
| claimed | done | promote | promote node with identical trees (§9) |
| in-review | done | reconcile | promotion PR merged (§9) |
| any open status | cancelled | human | `graph.sh transition <id> cancelled --human <name>`; any other actor gets exit 2 (GC47) |

- `needs_human` is a flag, not a status. `graph.sh flag <id> needs-human
  on|off` sets and clears it.
- The table covers `task`, `epic` and `promote` nodes. An `external` node has no
  legal transition: `graph.sh transition` on one exits 2 without writing. Its
  status changes only when its issue is closed or reopened outside the loop.
- `graph.sh transition <id> <to> [--actor agent|human|promote]` validates
  `(from, to, actor)` and exits 2 on an illegal transition, without writing (GC8).
- Reconcile's own fix records are validated against the same table before being
  applied. A record that fails validation is printed as a warning and skipped
  (GC65).

**`reconcile.jq`.** Input: `{nodes, prs, now}`. `prs` contains the open PRs plus the
PRs merged since the oldest open node was created; §6.2 and §6.3 describe the
backend queries. Output: a list of fix records `{op, id, from, to, reason}`. `op`
is `transition` (a status move), `reclaim` (rule 5), `ping` (rule 6) or `flag`
(rule 12); a `ping` and a `flag` move nothing (`from == to`), so the transition
table has no say over them. A
rule-3 record also carries an optional `pr`: the number of the merged PR it
applies, the same PR its reason `PR #<n> merged into <base>` names, so a backend
reads the PR from the record instead of parsing the reason. Other records have no
`pr`. The backend applies them, and `--fix` prints them as `fix: …` lines.

1. `blocked → ready` when every dep is `done`. Never while `needs_human`.
2. `ready → blocked` when deps are unmet.
3. **Merged PR → done, on every backend.** An agent PR with `task_id` X (X in any
   open status),
   `state=="merged"` and `base == X.target_branch` sets X to `done` (GC25, GC42).
   On github the backend applies this by closing the issue with `--reason completed`
   and a comment naming the PR. That is needed because GitHub's closing keywords
   only act on PRs into the default branch. Rule 3 acts once per (node, PR): a PR
   in X's `applied_prs` (§4.1) is skipped, so a task a human reopened is not
   re-closed by the same merge on every pass; a newer merged PR still closes it
   (GC72). Applying the rule records the PR: github writes the
   `AUTO-CLOSE: PR #<n>` comment, local appends the matching `comment` event.
   v0.2 tracks each PR separately, so a NEWER merged PR does close a reopened
   task; v0.1.4's H0 skipped any issue carrying an `AUTO-CLOSE: PR #` comment at
   all. A merged PR that closed the issue through GitHub's closing keyword counts
   as applied, although no `AUTO-CLOSE` comment exists for it (§4.1 `applied_prs`,
   GC75, owned by B2). Without that, after a human reopens such an issue with
   `BASE_BRANCH` = the default branch, rule 3 would re-close it once; v0.1.4 never
   did, because H0 is skipped on the default branch. Until B2 the gap is latent:
   reconcile does not drive the github board before B2.
4. **Open PR → in-review.** An open agent PR with `task_id` X while X is `claimed`,
   or while a `task`/`promote` node X is `ready` or `blocked`, sets X to
   `in-review` (GC43). `ready`/`blocked` are status drift: the claim was cleared or
   the status relabelled while the PR stayed open (GC69). Epics are excluded from
   the drift repair: an epic in `in-review` could never be closed by rule 7, so an
   epic is left to rules 1, 2 and 7. Rule 4 is applied before rules 1 and 2, so an
   open PR outranks the deps and a drifted node is not first moved between `ready`
   and `blocked`.
5. **Stale agent claims.** A claim with `by=="agent"` on an open node (never
   `done`/`cancelled`: a closed issue's leftover `claim:agent` is not a stale
   claim, so it gets no record and no warning), no open PR for the node,
   `now - updated_at > 4h` and `needs_human` false is released to `ready`, with the
   reason `RECLAIMED` (GC24). The github backend keeps the
   `RECLAIMED: agent claim was idle >4h…` comment text verbatim. As in v0.1.4,
   which released any stale `claim:agent` with no open PR whatever its status
   label, the release applies from `claimed`, `in-review`, `changes-requested`,
   `approved` (the PR closed unmerged) and `ready` (claim drift) (GC73). That
   includes a github `claim:agent` issue with a live `CLAIM` comment but no
   assignee, whose claim comes from the comment (§4.1): it is not ready while the
   claim is fresh (a `claim-task.sh` in flight), and is released once stale; the
   `RECLAIMED` comment voids the `CLAIM`. (A `blocked` node's stale claim goes
   through the existing `blocked → ready` row; with deps unmet, rule 2 returns it
   to `blocked` on the next pass, and `ready.jq` never admits it meanwhile.)
6. **Stale human claims.** A claim with `by=="human"` and `now - updated_at > 72h`
   gets exactly one `ping` record, emitted only when `pinged_at` is null (§4.1).
   Human claims are never released (GC44).
7. **Epics done.** An open epic with ≥ 1 child is set to `done` when every child is
   `done` or `cancelled` (GC45). v0.1.4 closed an epic when every child was
   CLOSED, but counted children for completion through `Part of epic #E` only;
   v0.2's single `children(epic)` also counts a `[Ee]pic #E` mention (§2
   exception 8).
8. **Warnings, never mutations,** printed on stderr:
   - `blocked on cancelled dep <id>`
   - `unknown dep <id>`
   - `cycle: <id> → … → <id>`, one per non-trivial SCC, with ` (SCC: <ids>)` appended
     when the cycle misses some of the SCC's members
9. **Approved, but not at the PR's head → in-review.** An `approved` task with an open agent
   PR (its `task_id`) whose `approved_at_head` is false (§4.2) goes back to
   `in-review` (GC77). An approval covers one head: once the head moves (a push, or
   the loop's own `rebase` action) no approve verdict covers what would merge, so
   the tick's review rule (rule 4 below) re-reviews it. The same holds when the
   head did not move but no approve verdict stands at it: an approval recorded
   with no verdict naming a head, an approve there that a later comment verdict
   superseded, or one that was dismissed or revoked. (A request-changes as the
   latest verdict at the head is rule 10's, which runs first.) In every one of
   these cases the node is then `in-review` with no standing approve or
   request-changes verdict at its head. A head with no verdict standing at it
   (none at all, or only a dismissed or revoked one, whether or not that left a
   `Reviewed-Head:` trailer there) is what rule 4 reviews: the node does not
   wait silently and is not escalated to `needs-human` (GC78). A head whose
   latest verdict is a comment is rule 12's on the next pass. The record's
   reason names the PR, its head and the actual cause, so `--fix` prints
   `fix: transition <id> approved -> in-review: PR #<n> head moved to <sha7> since its approval`
   when the PR's latest approval names another head (`approved_head_sha`
   is set and differs from `head_sha`, §4.2; an approve at the current head that
   was dismissed or revoked is still the latest approval, so that is not a moved
   head), and otherwise
   `fix: transition <id> approved -> in-review: PR #<n> has no approve verdict at its current head <sha7>`.
   With several such PRs for one task, the lowest PR number names the record.
   `needs_human` does not stop the move: a head a human pushed while resolving an
   escalation is re-reviewed as well. Rule 9 is applied after rules 4 and 10 and
   before rules 1 and 2; a PR that merged meanwhile is rule 3's (`done`), which
   runs first.
10. **Request-changes at the head → changes-requested.** An `in-review` or
   `approved` task with an open agent PR (its `task_id`) whose `verdict_at_head`
   is `request-changes` (§4.2: the latest verdict naming the PR's current head)
   goes to `changes-requested` (GC78), so the tick's patch rule (rule 2 below)
   takes the PR on the next plan. From `in-review` this is the transition the
   reviewer posts with its verdict; reconcile makes it when the reviewer did
   not. From `approved` no agent may make it: a request-changes that lands on an
   approved PR (at the approved head, or at a head pushed since) would otherwise
   leave the node `in-review` with a standing request-changes verdict at its
   head, which rule 4 below does not review again and nothing else moves. The
   record's reason names the PR
   and its head, so `--fix` prints
   `fix: transition <id> approved -> changes-requested: PR #<n> has a request-changes verdict at its head <sha7>`.
   With several such PRs for one task, the lowest PR number names the record.
   `needs_human` does not stop the move (the tick still takes no action on such
   a node). A `claimed` node is rule 4's first (`in-review`); the next pass
   applies rule 10. Rule 10 is applied after rule 4 and before rule 9; a PR that
   merged meanwhile is rule 3's (`done`), which runs first. Only a
   request-changes by a trusted author is one (§4.2, GC81): `verdict_at_head`
   ignores any other, so a request-changes written by someone without write
   access plans nothing here and cannot bounce a task.
11. **Approve at the head → approved.** An `in-review` task with at least one
   open agent PR (its `task_id`), every one of them with `approved_at_head` true
   (§4.2: the latest verdict naming the PR's current head is an approve), goes
   to `approved` (GC79). This is the transition the reviewer posts with its
   verdict; reconcile makes it when the reviewer did not, so the node does not
   wait forever on a transition nothing would make, and the tick's merge rule
   (rule 1 below) or a human takes the PR on the next plan. The record's reason
   names the PR and its head, so `--fix` prints
   `fix: transition <id> in-review -> approved: PR #<n> has an approve verdict at its head <sha7>`;
   with several PRs for one task, the lowest PR number names the record. One
   open agent PR of the task without an approve at its head stops the move:
   rule 9 would send the node straight back. `needs_human` does not stop the
   move (the tick still takes no action on such a node). A `claimed` node is
   rule 4's first (`in-review`); the next pass applies rule 11. Rule 11 is
   applied after rule 10 (a request-changes on any PR of the task wins) and
   before rule 9; a PR that merged meanwhile is rule 3's (`done`), which runs
   first. It runs none of the reviewer's side effects (`NOTIFY_APPROVE_CMD`).
   This rule turns a posted verdict into the node status that the merge rule
   reads, with no reviewer transition in between, so it rests on the trust
   rule of §4.2: `approved_at_head` is true only for an approve by a trusted
   author. An approve headed and trailered by anyone else plans nothing here,
   the node stays `in-review`, and rule 4 below still emits `review` for that
   head (GC81).
12. **Comment verdict at the head → needs-human, once.** An `in-review` task,
   `needs_human` false, with an open agent PR (its `task_id`) whose
   `verdict_at_head` is `comment` (§4.2) gets one `flag` record (GC80). A
   comment verdict decides nothing, and reviewing that head again would only
   add another one, on every tick, without bound; so rule 4 below does not
   review it, and reconcile hands the node to a human instead. The backend sets
   `needs_human` and posts the record's reason as a comment on the node (§6.1),
   and `--fix` prints
   `fix: flag <id> in-review -> in-review: REVIEW-NEEDS-HUMAN: PR #<n> has only a comment verdict at its head <sha7>. …`
   (the reason goes on to say what settles it). It is an escalation, so after
   each applied `flag` record `graph.sh reconcile --fix` runs
   `NOTIFY_ESCALATE_CMD`, when set: once per flagged node, since no later pass
   plans the node. The command's output goes to stderr; if it fails, that is
   reported on stderr and the reconcile carries on with its exit status
   unchanged. Without `--fix` nothing is run. On github the flag and its
   comment are two calls: a flag that landed while its comment failed (backend
   exit 6, §6.1) still runs the command, once, because the node is flagged and
   no later pass will plan it; the record is reported as
   `warn: partly applied flag …` with the reason to post by hand, and the pass
   stops there and exits 1. A flag that did not land runs nothing. With several such PRs for one
   task, the lowest PR number names the record. `needs_human` is the guard, so
   a node is flagged once: the next pass plans nothing for it. A human settles
   it by posting an approve or request-changes verdict at that head (rule 11 or
   10 then records it) or by pushing a new head, and clears the flag; clearing
   the flag while the comment is still the latest verdict at the head flags the
   node again. A head with no verdict, or whose only verdict was dismissed or
   revoked, is not rule 12's: rule 4 reviews it. An `approved` node is rule 9's
   first and a `claimed` node rule 4's (`in-review`); the next pass applies rule
   12. Rule 12 is applied after rules 10, 11 and 9; a PR that merged meanwhile
   is rule 3's (`done`), which runs first.

**`tick-plan.jq`.** Input: `{nodes, prs, flags: {parallel, auto_merge}, now}`.
Output: `{mode, actions: [{action, pr?, id?, reason}], board: {<status>: count},
waiting: [string]}`, where `action` is one of `merge`, `patch`, `rebase`, `review`,
`promote`, `start`.

Only **agent PRs** (`agent==true`) with a linked node ever produce PR actions. The
rules, in priority order, encode today's `delivery-tick` (GC12–GC20, GC39):

1. **merge.** Only when `auto_merge` is set. The PR is `open`, `mergeable=="clean"`
   and `checks` is `success` **or `none`** (parity: v0.1.4's "every check SUCCESS"
   is vacuously true with no checks). Its node is a `task` with status `approved`,
   and the approval is at the PR's current head: `approved_at_head` is true (§4.2:
   the latest verdict naming that head is an approve; a head whose latest verdict
   is a request-changes or a comment, also after an approve at that same head, is
   reviewed, not approved). An approved PR without it is listed in `waiting`
   (`… is approved, but no approve verdict stands at its head <sha7>: awaiting reconcile`)
   and never merged, with or without `auto_merge`; reconcile moves its node to
   `changes-requested` (rule 10) or back to `in-review` (rule 9) (GC77, GC78).
   An `in-review` task whose reviewer approved the head but never recorded it
   becomes `approved` by reconcile rule 11, and then merges here (GC79).
   Only a trusted author's approve makes `approved_at_head` true (§4.2), so an
   approve verdict written by an account without write access never leads to
   a merge, whatever the node's status (GC81).
   The PR has no `needs-human` label, and the node's `needs_human` is false.
   The PR's `base` equals the node's `target_branch`; an off-base PR is listed in
   `waiting` for a human. **At most one merge per `task_id`** per plan: among a
   task's PRs that pass every check above, the lowest PR number merges and the
   others are listed in `waiting` (GC70). `tick-merge.sh` re-applies all of these
   conditions (§10).
2. **patch.** The node is `changes-requested` and `needs_human` is false. There is
   **no iteration filter** (parity with v0.1.4). At `patch_iteration == 3` the
   dispatched `patch-task` performs the escalation itself: it sets `needs-human`,
   runs `NOTIFY_ESCALATE_CMD` and stops. So a task at the cap is escalated once
   rather than silently stranded (GC62).
3. **rebase.** The node is `approved`, `approved_at_head` is true,
   `mergeable=="conflicting"`, `patch_iteration < 3`, and `needs_human` is false.
   The rebase pushes a new head, so the next tick's reconcile sends the node back
   to `in-review` (rule 9) and rule 4 reviews that head before any merge (GC77).
4. **review.** The node is `in-review`, no verdict stands at the PR's current
   head (`verdict_at_head` is null), and
   `needs_human` is false; a PR labeled `needs-human` is not reviewed either
   (parity with v0.1.4: never act on needs-human items). So a head is reviewed
   when it has no verdict at all, and when the only verdict there was
   dismissed (github, gitea) or revoked (gitlab): `reviewed_at_head` may be
   true in the latter, and the head is reviewed again all the same. Such a
   node never waits silently and is never escalated to `needs-human` for it
   (GC78). A head whose only verdicts are by untrusted authors has no verdict
   (`verdict_at_head` null, `reviewed_at_head` false, §4.2) and is reviewed
   like any unreviewed head (GC81). A head with a standing verdict is not reviewed twice. With an
   approve or a request-changes it is listed in `waiting`
   (`… is reviewed at head <sha7>: awaiting its verdict transition`) until its
   node moves, by the reviewer's transition or by reconcile (rule 11 for an
   approve, rule 10 for a request-changes). With a comment as the latest
   verdict it waits on a human (GC80): the PR is listed in `waiting`
   (`… has only a comment verdict at its head <sha7>: awaiting a human (reconcile flags it needs-human)`)
   until reconcile rule 12 flags the node, and from then on the node's
   `<id> needs-human` line stands for it. No plan emits `review` for it.
5. **promote.** The node is a promote node with status `ready` and `needs_human`
   false (§9). A promote node whose gate went red is not re-run every tick
   (GC19).
6. **start.** The ready set, in `ready.jq` order, minus every node with an open
   agent PR. Such a node is never started, whatever its status (a cleared claim or
   a drifted `ready` label would otherwise spawn a duplicate implementation, and a
   module-less node has no lock to stop it); it is listed in `waiting`, and
   reconcile rule 4 repairs its status (GC70).

**Promotion PRs never produce merge actions**, even under `auto_merge` (GC39).

**Batch rules:**
- A node has exactly one status, so each PR matches at most one of patch, rebase and
  review. "One action per PR" holds by construction, and GC13 asserts it.
- Merge and promote actions are deterministic scripts, not agents. They run before
  the agent batch and do **not** count against N.
- In-flight = open agent PRs (approved-but-unmerged ones included) + `claimed` task
  nodes. Starts fill `cap - in-flight`.
- Each start's `(target_branch, module)` must be distinct from every in-flight
  task's and from every other start's. The module lock is per target branch (GC18).
  Nodes with no module are exempt.

**Modes:**
- Serial emits only the first non-merge, non-promote agent action. For starts it
  considers **only the top ready task**, with start cap 2. All merge and promote
  actions are still emitted ahead of it.
- Parallel takes agent actions in priority order, truncated to N. `tick-plan.sh`
  parses the flag (GC17): bare → 3; non-integer → 3; > 16 → 16; ≤ 1 → serial.

## 6. Graph backends

### 6.1 Backend contract

`backends/graph-<name>.sh <primitive> [args]`, sourced config, exit 0 on success:

| Primitive | Contract |
|---|---|
| `list` | **All** nodes (open and closed) as a JSON array of §4.1 nodes. Done and cancelled children are needed for started-epic ordering and epic completion, and closed deps are needed for readiness. The ceiling is `LIST_LIMIT` (github; GC10). |
| `show <id>` | One node. `--format md` renders title + body for agent prompts. |
| `journal <id> [n]` (local) · `events <id>` (github) | The node's events, one §4.4 object per line, oldest first: local's last `n` journal events (`graph.sh` asks for 10); github's whole comment thread (exit 3 at `LIST_LIMIT`). `graph.sh show <id> --events` prints them after the node. |
| `create <node-json>` | Creates a node, returns its `id`. |
| `update <id> <patch-json>` | Merges the patch fields (status, claim, needs_human, …). Used by `transition`/`reconcile`. |
| `claim <id> <actor> <run>` | **Atomic** test-and-set: succeeds only if the node is still `ready` with no claim. Exit 0 = owned, 1 = lost or not claimable. |
| `release <id> <reason>` | Clears the claim and returns the node to `ready` (or leaves `needs_human` set). |
| `comment <id> <text>` | Durable note on the node (github: issue comment; local: journal event). |
| `link <id> <dep-id> [via]` | Adds a blocking edge. github: `gh issue edit <id> --add-blocked-by <dep>`; `via` is recorded as a `Depends-on: #<dep> (via: …)` body line, because native links carry no label. local: appends to `deps`. |
| `flag <id> needs-human on\|off` | Sets or clears `needs_human` (github: the `needs-human` label). |
| `parent <id> <epic>` (github) | Sets the issue's native parent (`gh issue edit --parent`). Idempotent: a no-op when it already has that parent; refuses (exit 1, nothing written) to replace a different existing parent, since re-parenting is a human's call. Needs native relations (gh ≥ 2.94). Used by `migrate --apply`. |
| `migrate-plan` (github) | The edits `migrate` would make, as JSON; read-only. |
| `reconcile <record>` | Applies one fix record as a compare-and-set against the node as the plan saw it; exit 4 when the node changed. A `flag` record (§5 rule 12) sets `needs_human` and records its reason as a comment on the node (github: the `needs-human` label, then the comment, so a failing label edit adds no comment and exits 1 with nothing written, while a comment that fails after the label exits 6, "flagged, comment failed", which `graph.sh reconcile --fix` still escalates; local: both in one write), only while the node is not yet `needs_human` (else exit 4); the status is kept. |
| `unlock --force` (local) | Operator cleanup of a lock no process holds (§6.3). Not routed by `graph.sh`. |

`graph.sh` adds:
- `ready`;
- `reconcile [--fix]`;
- `transition <id> <to> [--actor …]`;
- `claim <id> <actor>` (policy pre-check, then the backend's atomic `claim`);
- `migrate [--apply]`, github only (§6.2): a dry run unless `--apply` is passed;
- `export`, which dumps nodes as JSON for backup and debugging.

### 6.2 `github` backend

- **Reads** one paginated `gh issue list --state all --json
  number,title,state,stateReason,labels,assignees,body,createdAt,updatedAt,blockedBy,parent,closedByPullRequestsReferences,comments`
  with `--limit "$LIST_LIMIT"`. `closedByPullRequestsReferences` only selects
  which issues to look up for GC75: an OPEN delivery issue with a closing-PR
  reference may have been closed by a closing keyword and reopened. The
  evidence is the issue timeline's `ClosedEvent.closer` (`gh api graphql`),
  verified read-only on public reopened issues: the reference list survives a
  reopen but also lists still-open linked PRs, and PRs into non-default bases
  never appear in it. If the result count equals `LIST_LIMIT`, it exits 3
  naming the key (GC10). v0.1.4 silently truncated at 500/1000 and read out-of-window
  deps as OPEN. `gh pr list` is never called without an explicit `--limit`; v0.1.4
  used the default 30, which blinded the stale-claim reaper (GC33).
- **Referenced non-delivery issues.** An issue with none of the `task` / `epic` /
  `promote` labels is emitted as an `external` node (§4.1) only when the graph
  references it:
  - as a dep target of some node (native `blockedBy` or a `Depends-on:` line);
  - as an epic child: an entry of an epic's `- [ ] #N` checklist, or an issue whose
    `epic` derivation (native parent, else the `[Ee]pic #E` body match, §4.1) names
    an `epic` node.

  Every other unlabelled issue is dropped. A referenced number with no issue in the
  read stays an unknown dep (GC7). This only selects what to store; readiness and
  legality stay in `lib/*.jq` (§3 rule 1).
- **PRs for reconcile.** Reconcile receives `forge.sh pr-list --state open` plus
  `forge.sh pr-list --state merged --since <oldest open node's created_at>`. Rule 3
  needs the merged set; §7.3 maps the merged feed per forge (GC67).
- **Native relations.** `blockedBy.nodes[].number` and `parent.number` (shape
  verified 2026-11-08: `{"blockedBy":{"nodes":[{"number":7,"state":"OPEN",…}],"totalCount":3},"parent":{"number":1,…}}`).
  Requires gh ≥ 2.94.0. On older gh (detected by `gh --version`), the backend reads
  without the `blockedBy,parent` fields, uses text edges only, and prints one warning
  per invocation: `gh < 2.94.0: native relations ignored` (GC56).
  - Native relations on GitHub Enterprise Server need GHES ≥ 3.19 (UNVERIFIED).
  - The page size of nested `blockedBy` connections under `gh issue list` is
    UNVERIFIED. When `totalCount` exceeds the returned `nodes`, the backend re-reads
    that issue with `gh issue view --json blockedBy` (GC64).
- **Comments are read in full.** `gh issue list --json comments` returns at most
  the first 100 comments per issue and exposes no total (verified 2026-11-08, gh
  2.96.0: 100 for an issue whose `gh issue view --json comments` returned 229).
  The backend therefore re-reads every issue whose listed `comments` has 100 or
  more entries with `gh issue view <n> --json comments`, which pages them all, so
  `applied_prs`, `pinged_at` and the claim never silently truncate (§2 exception 2,
  GC74). An issue short on both `blockedBy` and `comments` is re-read once for both.
- **Trailer block.** The machine keys `Delivery-Target:`, `Delivery-Plan:`,
  `Delivery-Promote-To:` and `Delivery-Task:` are read **only** from the body's
  trailer block. The body is split into paragraphs on blank lines: empty, or
  only whitespace, visible or not (spaces, tabs, NBSP, em-space and the other
  Unicode spaces, ZWSP, BOM). `\r` and trailing spaces, tabs and NBSPs on each
  line are ignored. The rule, in the spirit of git's trailer parser:
  1. The **key paragraph** is the body's last paragraph whose **first line** is
     a key line: `<Key>: <value>` at column 0, with a non-empty value.
  2. The **trailer block** is that paragraph's leading run of trailer lines:
     - a key line;
     - a `Depends-on:` line;
     - a `Part of epic #E` line (any text may follow the number).

     The last two take the same line lead the edge and parent parsers accept
     (indentation, one `-`/`*`/`+` or `1.`/`1)` bullet, `**` bold; §2
     exception 7). So a line that counts as an edge is always a trailer line.
     The run ends at the first other line, and that line and everything after
     it are ignored.

  With no key paragraph, every key takes its default (`target_branch` =
  `BASE_BRANCH`, the others null). Within the block the first line of a key
  wins, and its value is the first whitespace-delimited token. A key line
  anywhere else is prose: above the block, in a paragraph it does not open, or
  below the end of the run. That is what keeps a contract or a human body edit
  from stealing `plan_ref` (a re-apply would then duplicate the node),
  retargeting the node, or naming its promotion. `show` warns on stderr for
  each such prose key line (`gh_stray_key_lines`).

  *What an append below the machine block keeps.* The block (its keys and its
  edges) survives every append **except one that writes a paragraph opening
  with a key line**:
  - any line typed directly under the block, without a blank line: prose
    (`Update: …`), a checklist item, any `Depends-on:` / `Part of epic` form
    (it joins the run as an edge), a key line (it joins the run; the block's
    own earlier line of that key wins), or an em-space/ZWSP line;
  - any paragraph after a blank line that does not open with a key line: prose,
    a lone `Depends-on:` or `Part of epic` paragraph, one that opens with
    `Depends-on:` and names a key later, or a fenced block whose first line is
    the fence.

  The one exception is the accepted trade-off. A paragraph a human writes below
  the block that opens with a key line becomes the block, exactly as editing
  the block would (`Delivery-Target: main\n\nThanks!` reads `main`). That
  includes a fenced example in which a key line sits alone between blank lines.
  It grants nothing new, since editing the body needs the same rights as
  editing the block. It is an accidental footgun, so `show` warns about the
  machine lines it displaces.

  *Why this rule, not "last paragraph" or a fixed separator.* If only the last
  paragraph counted, any append would silently drop `plan_ref` and the target,
  and a re-apply would duplicate the node: the very harm the rule exists to
  prevent. A fixed separator (an HTML comment marker) was rejected for two
  reasons. It would have to be written into every existing body: a live
  mutation, plus a fallback rule for bodies not yet migrated. And it protects
  nothing more, since anyone who can append below the block can edit the block
  itself. Fenced code is not special-cased: an unclosed fence above the block
  must not hide it.

  *Writers.* `create` always writes the block last, opening with
  `Delivery-Target:`. `link` appends its `Depends-on:` lines below the body's
  last non-blank line (below). Every value either writes is checked before any
  `gh` call: keys by `gh_trailer_token` (one token, no whitespace of any kind)
  and vias by `gh_via_ok` (one line that the read takes back unchanged). So
  what they write always reads back whole. Bodies written by v0.1.4 and earlier
  v0.2 creates put their key lines last, with a key line first, so they read
  unchanged.

  `Depends-on:` and `Part of epic #E` remain human-authored body conventions.
  They are read on any line, but only when the keyword starts the line (the
  line lead above): a mid-line or quoted mention adds no edge and gives
  `migrate` no parent (§2 exception 7). The `epic` field's `[Ee]pic #E` body
  fallback keeps v0.1.4's match anywhere (§4.1); it orders nodes and adds no
  edge. The parse functions are pure jq in `backends/graph-github.jq`, callable
  from outside the backend on any `{body}`: `gh_trailer_block`,
  `gh_trailer_keys`, `gh_text_edges`, `gh_stray_key_lines`, `gh_trailer_token`
  and `gh_via_ok`.
- **Events.** `graph.sh show <id> --events` (§4.4) reads the comment thread with
  `gh api --paginate repos/{owner}/{repo}/issues/<n>/comments?per_page=100` and
  follows every page. Each comment becomes `{ts: created_at, actor: user.login,
  run: null, op: "comment", id: "<n>", from: null, to: null, body}`, oldest first
  (the backend's `events <id>` primitive, `gh_comment_events`). A thread of
  `LIST_LIMIT` or more comments exits 3 (GC10). The issue timeline (label edits,
  closes) is not read.
- **Claims are unchanged.** The comment-ordered Lamport lock (`lib/claim-winner.jq`,
  `lib/orphan-claims.jq`) is reused as is; GitHub offers no compare-and-set on
  assignment.
- **Writes:**
  - `create` uses `gh issue create --blocked-by … --parent …` plus labels. It
    always ends the body with its own trailer block, after a blank line, even
    when the contract already carries those keys: `Delivery-Target:` (always;
    `BASE_BRANCH` when unset, so the block always has a key line),
    `Delivery-Plan:`, `Delivery-Promote-To:` (promote nodes only, where it is
    required), then any text edges. Every key value must be one token (no
    whitespace) and a dep's `via` one line that reads back unchanged; `create`
    refuses anything else (exit 1, nothing written). It never creates
    `external` nodes.
  - `link` with a `via`, or on a gh without native relations, records a
    `Depends-on: #<dep> (via: …)` line: in place if the body already has that
    dep's line, else directly below the body's last non-blank line, so it joins
    the trailer block when nothing was appended below it (any `Depends-on:`
    line counts as an edge wherever it sits). The via gets `create`'s check
    (`gh_via_ok`): a multi-line via, or one with leading or trailing
    whitespace, exits 1 before any `gh` call.
  - status changes are label edits, as today.
  - `done`/`cancelled` are issue close with `--reason completed|"not planned"`.
- **`graph.sh migrate`** is idempotent. For every open task, it adds a native
  blocked-by for each legacy `Depends-on:` ref and sets the native parent from
  `Part of epic #E` (through the `parent` primitive, §6.1), both read at line
  start only (trailer block, above). Text lines are left in place (GC48). It is
  a **dry run by default**: it prints each planned edit as a JSON line
  (`{op: "link", id, dep}` / `{op: "parent", id, epic}`) and writes nothing.
  Only `graph.sh migrate --apply` writes, so GC48's "first run" means the first
  `--apply`.
  - Operational notes (runbook §10.1): run `--apply` against a live repo only
    with line-start `Depends-on:` parsing in place (#77, merged in B1c); before
    it, mid-line prose such as "verify `Depends-on: #1` handling" would become a
    real native edge. A `Part of epic` target is not verified to be an epic, so
    a parent cycle could wedge `--apply`; GitHub's 100-sub-issue limit is not
    pre-checked by `migrate` (`plan.sh apply` checks it).
  - It refuses to exceed 50 blockers per issue: it prints the offender and exits 1.
    The cap is from GitHub's changelog of 2025-08-21: "You can link up to 50 issues
    for each relationship type". It is not in the REST reference, so it is enforced
    defensively.
  - The cap only affects `migrate` and `plan.sh apply` edge creation. §9's design
    does not depend on its exact value.
- **Labels added to the taxonomy:** `promote` (node kind).

### 6.3 `local` backend

**Store.** `STATE_DIR`, defaulting (when empty) to `$(git rev-parse
--path-format=absolute --git-common-dir)/delivery`. Every worktree of the clone
resolves the same directory, it is never tracked, and it survives branch switches
(GC27).

```
<STATE_DIR>/
  store.json          {"schema":1,"created_at":…}
  epics/<epic-id>.json {"schema":1,"epic":<node>,"nodes":[<task|promote nodes>]}
  events.jsonl        append-only journal (one JSON object per line)
  lock/               present only while held; contains owner (host pid run ts)
```

- Nodes whose `epic` is null live in `epics/inbox.json`.
- **Ids.**
  - Plan-applied nodes use their plan id.
  - `apply` refuses an id that already exists with a different `plan_ref`, so ids
    stay unique across plans (GC35).
  - `graph.sh create` without an id assigns `<epic-id>-<n>`, with `n` = 1 + the
    highest existing numeric suffix in that epic (GC66).
- **Minimum git.** `--path-format` needs git ≥ 2.31; `init` checks it.
- The epic node itself is in its file's `epic` field.
- `schema` mismatch → refuse with the expected vs found version. No implicit
  migrations.

**Lock.**

Every mutating primitive runs inside `with_lock`, which:
1. Calls `mkdir "$STATE_DIR/lock"`. `mkdir` is atomic on POSIX; `flock` is not used
   because macOS lacks it.
2. Immediately writes `lock/owner` as `host pid run epoch`.
3. On `mkdir` failure, retries with backoff for up to `LOCK_WAIT_SECONDS`, then exits
   75 (EX_TEMPFAIL). `LOCK_WAIT_SECONDS` is an environment-only knob, default 30,
   which lets tests shorten it.
4. Runs the critical section.
5. Removes the lock in a trap: `rm -rf "$STATE_DIR/lock"`.

A lock is **stale** only when all of the following hold:
- `lock/owner` exists. A lock with no owner file is a holder between steps 1 and 2,
  and is treated as live.
- The owner's host equals this host.
- The owner's pid is not alive. `kill -0` must fail with ESRCH; EPERM means alive.
- It is older than `LOCK_STALE_SECONDS` (default 120), judged by the epoch in the
  owner line, never by file timestamps.

Breaking a stale lock is itself serialized:
1. The breaker takes `mkdir "$STATE_DIR/lock.break"`. It writes the same owner line
   as the lock. A `lock.break` is itself stale only under the same rule as `lock`:
   its owner on this host with a dead pid, judged by the epoch in its owner file.
   No `stat` is needed. A stale `lock.break` is removed by re-checking the same
   owner line under its own `mkdir lock.break.reap` step; that step's owner is
   checked the same way, and a crash there needs operator cleanup (`graph.sh
   unlock --force`).
2. It re-reads `lock/owner` and re-checks staleness against the **same owner
   line** it judged stale.
3. Only then does it remove `lock` and append a `lock-broken` event.
4. It releases `lock.break`, then retries step 1.

So two concurrent breakers can never delete a lock that a third process acquired in
between (GC22).
- Readers (`list`, `show`) take no lock. Writers replace files atomically: write
  `<file>.tmp.$$` in the same directory, then `mv` it over the target. A reader
  therefore always sees a whole file.

**Derived fields.** Stored nodes carry neither `pinged_at` nor `applied_prs`; both
are derived on read (`list`, `show`) from the node's journal `comment` events, and
`create`/`update` refuse them as input:
- `pinged_at`: the `ts` of the newest event whose body starts `STALE-CLAIM-PING`
  (GC44).
- `applied_prs`: the ascending, deduplicated PR numbers of every event whose body
  starts `AUTO-CLOSE: PR #<n>`, parsed as on github (§4.1): the digits directly
  after the prefix, kept only when > 0. C2 appends that event when it applies
  rule 3 (GC72).
- A journal line that does not parse as one JSON object, or holds a NUL byte (a
  torn or NUL-padded line), is skipped on its own with a warning, so it never hides
  the events beside it.

**Journal.**
- Every mutation appends `{ts, actor, run, op, id, from, to, body}` to `events.jsonl`
  inside the same lock. `op` is one of `create` | `claim` | `release` | `reclaim` |
  `transition` | `comment` | `link` | `apply` | `lock-broken`.
- There is no `update` or `flag` op: both journal as `transition`. `from`/`to`
  are the node's status before/after, so `from == to` when the status did not
  change. A `flag`'s body is `needs-human on` / `needs-human off`; an
  `update`'s body is the patch.
- The epic files are the source of truth. The journal is the audit trail, and in
  v0.3 the metrics input. `graph.sh show <id> --events` prints the node's last 10
  events after the node (opt-in, so a plain `show` stays exactly one node). Its
  lines are the journal lines as stored: the §4.4 event shape, which github's
  comment events share.

**Claim.**
- `with_lock`: re-read the node, require `status=="ready"` and `claim==null`, then
  set the claim (`by: "agent"`) and `status: "claimed"`, and append a `claim` event
  (GC21).
- A human claim is `graph.sh claim <id> --human <name>` (`by: "human"`). It is never
  auto-released, as with GitHub UI claims.

**Ground truth.**
- `reconcile` receives the same PR sets as on github (§6.2): open PRs, plus PRs merged
  since the oldest open node was created. This is how a merge on the forge becomes
  `done` locally (GC25).
- Precedence: forge PR merged > forge PR open > stored status.

**Visibility.** With no issue tracker, a PR body must stand alone:
- `next-task` copies the node's Context and Acceptance criteria into it, as
  `forge.sh` markdown;
- `task-status` renders the board from `graph.sh list`.

## 7. Forge seam

### 7.1 Contract — `forge.sh <op>` → `backends/forge-$FORGE.sh`

| Op | Contract |
|---|---|
| `whoami` | The login of the authenticated account. |
| `pr-create --head H --base B --title T --body-file F [--draft] [--label L]…` | Returns `{number, url}`. `--label` is repeatable; each names an **existing** label, applied to the new PR on every adapter. Each value is exactly one label, never split: a name containing a newline or CR is refused on every adapter, and one containing `,` on github and gitlab (gh CSV-splits `--label`, so github also refuses `"`; GitLab label titles cannot hold `,`), each with exit 1 before any request. A repeated name is applied once. `pr-create` never creates a label: an unknown name exits 1 before the PR is created (github: gh's own name resolution; gitlab: checked against the project's labels, since the create would otherwise make it; gitea: resolved name→id, repo then owner-org labels). gitlab and gitea attach the labels in the create request itself. github cannot (`gh pr create` creates the PR, then labels it in a second request); if that second request fails, the adapter exits 1 naming the created PR's URL, so the caller finds it with `pr-find --head` instead of opening a duplicate. |
| `pr-view <n>` | A §4.2 PR, including `patch_iteration`, `reviewed_at_head`, `approved_at_head`, `verdict_at_head` and `approved_head_sha`. All five count trusted authors only (§4.2), which costs the adapter extra reads (§7.3). |
| `pr-list [--state open\|merged] [--since ISO]` | All matching PRs, **fully paginated** (GC32). Elements carry every §4.2 field. When the forge's list endpoint omits a field (GitLab `head_pipeline`; GitHub `comments`/`reviews` used for `patch_iteration`, `reviewed_at_head` and `approved_at_head`), the adapter hydrates it per PR. |
| `pr-find --head H` | The open PR for a head branch, or empty. |
| `pr-review <n> approve\|request-changes\|comment --sha S --body-file F` | Posts a verdict and returns `{posted, form: "formal"\|"comment", url}`. The adapter appends `Reviewed-Head: S` to the body. If the forge rejects a self-review, it falls back to a comment-form review with the same body (GC29). If `*_REVIEW_TOKEN` is set, it posts under that identity instead (GC58). |
| `pr-reviews <n>` | `[{author, verdict, body, at, commit, trusted}]`, used to verify a verdict landed. `trusted` (bool) says whether the entry's author is trusted (§4.2): an entry with `trusted: false` is listed but counts for nothing in `pr-view`. |
| `pr-comment <n> --body-file F` / `pr-comments <n>` | Post / list plain comments. |
| `pr-merge <n> --method squash\|merge --sha S` | Merges only if the head is still S (GC30), then re-reads the PR and exits 0 **only if `state=="merged"`**. On github, `gh pr merge` without `--auto` can still enable auto-merge when requirements are pending; the re-read catches that, and the adapter then disables it (`gh pr merge --disable-auto`) and exits 1 (GC63). The source branch is deleted on squash. |
| `pr-set-base <n> <branch>` | Retarget the PR. |
| `pr-files <n>` / `pr-diff <n>` | Changed paths / unified diff. |
| `ci-failures <n>` | Best-effort failing-job log text. Exit 4 = unsupported: the patcher then reproduces the failure by running `GATE_CMD` locally. |
| `label-ensure <name> <color> <description>` | Makes sure a repo-level label exists, so `pr-create --label` can apply it. `<color>` is 6 hex digits without `#` (else exit 2); `<name>` obeys the same one-label rules as `--label`. A label the forge already offers the repo (github: the repo's; gitlab: the project's or an ancestor group's; gitea: the repo's or the owner org's) is left untouched and returns `{name, created: false}`; a missing one is created on the repo and returns `{name, created: true}`. `init` calls it for `agent-authored` and `needs-human` on every forge and both graph backends. |

### 7.2 Adapters

- **github:**
  - `gh pr …`, with an explicit `--limit` on every list;
  - `gh pr view --json number,url,state,headRefName,baseRefName,headRefOid,mergeable,mergeStateStatus,statusCheckRollup,body,labels,comments,reviews,author,closingIssuesReferences`;
  - `ci-failures` uses `gh run view --log-failed`.
- **gitlab:** `curl` against `${FORGE_URL}/api/v4/projects/<url-encoded FORGE_REPO>/merge_requests…`
  with header `PRIVATE-TOKEN: $GITLAB_TOKEN`.
- **gitea:** `curl` against `${FORGE_URL}/api/v1/repos/<owner>/<repo>/pulls…` with
  header `Authorization: token $GITEA_TOKEN`. Forgejo is covered by the same adapter.
  - It is a GitHub-compatible API fork. Divergences are recorded in the adapter
    header as they are found.
- **Defaults and tokens:**
  - `FORGE_URL` and `FORGE_REPO` default from `git remote get-url origin`, for both
    https and ssh remote forms.
  - Tokens come from the environment only. They are never stored in
    `.claude/delivery.conf` (a checked-in file).
- **`FORGE_DRY_RUN=1`** makes the curl adapters print `METHOD PATH` plus the JSON
  body instead of sending it. Tests assert against that (GC31). The github
  adapter honours it for `label-ensure` only: it prints the `gh label create`
  call instead of running it. `delivery-init.sh` honours it for every label it
  would create: it accepts only that documented output from `label-ensure`, and
  on the github graph backend it prints the label taxonomy's `gh label create`
  calls instead of running them.

### 7.3 Normalization map

Verified 2026-11-08 against docs.gitlab.com (REST v4) and the live Gitea
(`gitea.com/swagger.v1.json`, 29.0.0+dev) and Forgejo
(`codeberg.org/swagger.v1.json`) specs. "(src)" means confirmed in forge source code,
not in the docs.

| §4.2 field / op | github (`gh`) | gitlab (`/api/v4/projects/:id`, `:id` = URL-encoded path) | gitea / forgejo (`/api/v1/repos/{o}/{r}`) |
|---|---|---|---|
| `number` | `number` | `iid` (**never** the global `id`) | `number` |
| `state` | `OPEN`/`MERGED`/`CLOSED` | `opened`→open, `merged`→merged, `closed`/`locked`→closed | `merged==true`→merged; else `state` `open`/`closed` |
| `head`/`base`/`head_sha` | `headRefName`/`baseRefName`/`headRefOid` | `source_branch`/`target_branch`/`sha` | `head.ref`/`base.ref`/`head.sha` |
| `mergeable` | `mergeStateStatus` CLEAN→clean, DIRTY→conflicting, BLOCKED/UNSTABLE/BEHIND→blocked, else unknown | `detailed_merge_status`: `mergeable`→clean; `conflict`/`need_rebase`→conflicting; `unchecked`/`checking`/`preparing`/`approvals_syncing`/`ci_still_running`→unknown (re-poll); everything else→blocked | `mergeable` field: `true`→clean; `false` on every read of the bounded re-poll→conflicting (it also reads `false` while the conflict check runs); absent/null, or `false` not confirmed→unknown. Separately, a 405 "try again later" from the merge POST makes `pr-merge` re-poll, then exit 1. |
| `checks` | `statusCheckRollup` (every conclusion SUCCESS/NEUTRAL/SKIPPED→success; any FAILURE/ERROR/CANCELLED/TIMED_OUT/ACTION_REQUIRED/STARTUP_FAILURE→failure; else pending; empty→none) | `head_pipeline.status` (present only on the single-MR GET, so `pr-list` hydrates it): `success`→success; `failed`/`canceled`/`canceling`→failure; null→none; else pending | `GET /commits/{sha}/status`: `total_count==0`→none; `success`→success; `error`/`failure`→failure; `pending`→pending; `warning`/`skipped`→success (one statement in the adapter header; Gitea Actions posts one status per job (src)) |
| `pr-create` | `gh pr create` (`--label L` per label: resolved before the create, applied after it by a second `updatePullRequest`) | `POST /merge_requests` `source_branch,target_branch,title,description[,labels]` → `iid,web_url`; `labels` is comma-separated and **creates** unknown labels, so names are checked first against `GET /labels?include_ancestor_groups=true` | `POST /pulls` `head,base,title,body[,labels]` → `number,html_url`; `labels` is label **ids** (unknown ids are silently dropped (src)), resolved by name from `GET /repos/{o}/{r}/labels`, then `GET /orgs/{owner}/labels` (a fallback: 404 = a user owner, 403 = a token without `read:organization`; both mean no org labels) |
| `label-ensure` | `gh label list --json name --limit $LIST_LIMIT`, then `gh label create` (never `--force`) | `GET /labels?include_ancestor_groups=true`, then `POST /labels` `name,color,description` | the `pr-create` label lookup, then `POST /repos/{o}/{r}/labels` `name,color,description` |
| `pr-list` / `pr-find` | `gh pr list --limit $LIST_LIMIT` / `--head` | `GET /merge_requests?state=opened&per_page=100`, following `x-next-page` until empty (`x-total` is omitted above 10k) / `&source_branch=` | `GET /pulls?state=open&limit=<max_response_items>&page=n`, following `Link rel=next` / `GET /pulls/{base}/{head}` (Forgejo also has a `head` filter) |
| `pr-list --state merged --since T` | `gh pr list --state merged --search "merged:>=T" --limit $LIST_LIMIT` (gh has no `--since`) | `GET /merge_requests?state=merged&updated_after=T&per_page=100`, then client-side `merged_at >= T` | `GET /pulls?state=closed` paged; keep `merged==true && merged_at >= T`. The swagger has no `since`, so paging stops once `updated_at < T` with `sort=recentupdate`. |
| `pr-review` approve | `gh pr review --approve` | `POST /merge_requests/:iid/approve` with `sha` (409 if not head). The endpoint takes no body, so the verdict body (with `Reviewed-Head:`) is **also** posted as a note. | `POST /pulls/{n}/reviews` `event=APPROVED, commit_id` |
| `pr-review` request-changes | `--request-changes` | **No REST endpoint.** Always comment form: a note whose body starts `## Adversarial review — verdict: REQUEST_CHANGES` | `event=REQUEST_CHANGES` |
| self-review rejection | GitHub rejects on own PR | author approval is blocked by default (the setting is Premium+; behavior on Free is UNVERIFIED) | 422 "approve/reject your own pull is not allowed" (src); `COMMENT` is allowed |
| `pr-reviews` | formal `reviews`, then every PR comment that is a verdict (below) | `GET .../approvals` (`approved_by[].user.username`) + `GET .../notes` (verdict-headed, non-`system`) | `GET /pulls/{n}/reviews` (`state, user.login, commit_id, stale, dismissed`), then every issue comment that is a verdict (below) |
| trusted author (§4.2) | `authorAssociation` (on `reviews[]` and `comments[]`) is `OWNER`/`MEMBER`/`COLLABORATOR`; or `comments[].viewerDidAuthor`; or `author.login` equals `gh api user` `.login` (reviews carry no `viewerDidAuthor`) | `author.id` equals `GET /user` `.id`; or `GET /members/all/:user_id` → 200 with `access_level >= 30` and `state` `active` (404 = not a member) | `user.login` equals `GET /user` `.login`; or `GET /collaborators/{login}/permission` → 200 with `permission` `write`/`admin`/`owner` (403 unless the token's user is a site admin, a repository admin, or `{login}` itself (src)) |
| `pr-comment(s)` | `gh pr comment` / `comments` | `POST/GET .../notes` (`sort=asc`) | `POST/GET /issues/{n}/comments` (no documented pagination: use `since`) |
| `pr-merge` | `gh pr merge --squash\|--merge --match-head-commit S` | `PUT .../merge` `squash, should_remove_source_branch, sha` (405 not mergeable, 409 sha mismatch) | `POST /pulls/{n}/merge` `Do=squash\|merge, delete_branch_after_merge, head_commit_id` (409 conflicts / head out of date) |
| `pr-set-base` | `gh pr edit --base` | `PUT /merge_requests/:iid` `target_branch` | `PATCH /pulls/{n}` `base` |
| `pr-files` / `pr-diff` | `gh pr diff --name-only` / `gh pr diff` | `GET .../diffs` (`new_path`; `/changes` is deprecated) | `GET /pulls/{n}/files` / `GET /pulls/{n}.diff` |
| `ci-failures` | `gh run view --log-failed` | job traces of the head pipeline (best effort) | exit 4 (unsupported) |
| auth header | gh auth | `PRIVATE-TOKEN: $GITLAB_TOKEN` | `Authorization: token $GITEA_TOKEN` |

**Comment-form verdicts (D4).** Every adapter shares one rule,
`backends/forge-verdict.jq`: a comment (a GitLab note) is a verdict when its first
non-blank line matches `^## .*verdict: (APPROVE|REQUEST_CHANGES|COMMENT)` (any
case); `verdict` comes from that heading and `commit` from the body's
`Reviewed-Head:` trailer. So `pr-reviews` returns the comment fallback on github
and gitea too, not only formal reviews. When posting a comment-form verdict, the
github and gitea fallbacks prefix `## Adversarial review — verdict: <VERDICT>`
unless the body's first non-blank line already is a heading naming that verdict;
gitlab, where every verdict is a note, refuses a body whose heading names a
different verdict.

**The verdict at a head.** The same module holds the one rule for which verdict
stands at a head, applied by every adapter to its own `pr-reviews` list:
`verdict_at_head`, `approved_at_head` and `approved_head_sha` (§4.2). The latest
verdict naming the head wins, whatever its form, so an approve is superseded by
a later request-changes or comment verdict at the same head, and the reverse.
An entry that is not a standing verdict is skipped: github's `DISMISSED` review
state, gitea's `dismissed` review, and on gitlab a revoked approval. GitLab keeps
the APPROVE note of a revoked approval and records the revocation as a system
note by the revoking user, `unapproved this merge request`; the adapter reports
an APPROVE note as `dismissed` when its author has such a system note at or
after it (a note or revocation with an unreadable timestamp counts as revoked).
A later `pr-review approve` posts a new note, which stands (GC78).
`approved_head_sha` alone also reads the skipped entries: a dismissed review or
a revoked approval is still the latest approval of its head (§4.2), so rule 9
does not report a head as moved when its approve was dismissed or revoked
(GC77).

**Trusted authors (GC81).** Each adapter marks every entry of its `pr-reviews`
list `trusted` by the lookup in the map above, and `forge-verdict.jq` drops the
untrusted ones before it applies the rules of the two paragraphs above
(`reviewed_at_head` included). `patch_iteration` is computed the same way, over
the PR's comments (gitlab: its non-system notes), each marked by the same
lookup. The lookups, and where each one fails closed:

- **github** reads trust from the `gh pr view` JSON it already has, plus one
  `gh api user` per call for the authenticated login. An entry with no
  `authorAssociation`, or any other value (`CONTRIBUTOR`, `NONE`, …), is
  untrusted; when `gh api user` fails, the login is unknown and matches nobody.
  The association is GitHub's: `MEMBER` is any member of the owning
  organization and `COLLABORATOR` anyone invited to the repository, whatever
  their role, so it can be wider than write access on an organization that
  grants members or outside collaborators less.
- **gitlab** and **gitea** look up, once per call, each author of an approval
  or review and of a comment that is verdict-headed or carries a
  `Reviewed-Head:` or `Patch iteration: n/m` line; the authenticated user needs
  no lookup. An author with
  no id (gitlab) or login, a 404, and a 401/403 are untrusted; the adapter
  notes a 401/403 on stderr once per call, since it then trusts only the
  authenticated user. On gitea and forgejo that 403 is the answer to any token
  whose user is not a repository admin, so a separate reviewer account's
  verdicts, and a separate patcher account's iteration comments, count only
  when the loop's token has repository admin.
- **A failed read is not an untrusted author.** A transport error or any other
  status on a trust lookup (or on `GET /user`) fails the call with exit 1, as
  any other failed read does. Reading it as "nobody is trusted" would make
  every approved PR look unapproved for one tick, and rule 9 would send each
  task back to review.

**Adapter rules from the verified contracts:**

- **Pin the head SHA on every verdict and merge** (`sha` / `commit_id` /
  `head_commit_id` / `--match-head-commit`). That way a push racing a verdict cannot
  be merged on.
- **`unknown` is re-polled, never merged.** Re-poll up to 3 times with backoff, then
  report `unknown` (GC57).
- **A gitea `mergeable: false` is confirmed before it is `conflicting`.** Gitea's
  bool reads `false` for a few seconds while its conflict check re-runs (right
  after the base or head moved), and the API does not say which. So an open PR
  that does not read `true` shares the same bounded re-poll (3 re-reads, backoff
  2 s, 4 s, 6 s): the first `true` is `clean`; `false` on all 4 reads is
  `conflicting`; anything else is `unknown`, never `clean`. A genuine conflict is
  therefore still reported within that wait, and a transient `false` no longer
  costs a rebase dispatch (§5 `tick-plan.jq` rule 3; GC76).
  **The wait is 12 s per call, whatever the number of PRs.** `pr-view`, `pr-list`
  and `pr-find` each run that one backoff for the whole call and, after each
  sleep, re-read every PR still unsettled, so a listed PR is read on the schedule
  `pr-view` gives it and N conflicted or WIP PRs cost a list that one wait, not N
  of them. The cap bounds the sleeps, not the number of re-reads: a list still
  makes up to 3 extra GETs per unsettled PR, so its wall time grows with N by the
  request latency. A `false` not confirmed by the end of the call's wait reads
  `unknown`, never `clean` and never `conflicting`. A re-read that fails (a
  transport error, a non-2xx answer, a body that is not a PullRequest) fails the
  call with exit 1 and a message naming the PR; it is never taken for a null
  read.
- **Separate reviewer identity, optional.** Self-review rejection is the norm on
  every forge. If `GITLAB_REVIEW_TOKEN` / `GITEA_REVIEW_TOKEN` / `GH_REVIEW_TOKEN` is
  set in the environment, `pr-review` posts under it, which restores formal reviews.
  Otherwise it posts the comment form, and the graph status is the verdict of record,
  as design spec §13.2 already specifies.
- **Merge style is project-level on GitLab.** The project's merge method decides
  whether `squash:false` produces a merge commit. On Gitea, a `Do` value the repo
  disallows returns 405. So `PROMOTE_MERGE_METHOD=merge` requires merge commits to
  be enabled on the forge. `init` prints this requirement, as it prints today's
  `gh repo edit` advice.
- **Forgejo uses `Do`.** Its spec names the merge field `Do`, Gitea's newer spec
  names it `do`, and Go decodes JSON case-insensitively. The adapter sends `Do`
  (works on both: UNVERIFIED against a live instance).
- **Unverified items:** GitLab rate-limit headers (the adapter backs off on 429
  regardless); fork-head PRs (out of scope: same-repo branches only).

## 8. Plan files

### 8.1 Schema — `PLANS_DIR/<plan>.plan.json` (default `docs/plans/`)

```json
{
  "schema": 1,
  "plan": "graph-portability",
  "spec": ["docs/delivery_graph_spec.md"],
  "target_branch": "release/0.2.0",
  "promote_to": "main",
  "epics": [
    {"id": "policy-core", "title": "Policy core", "goal": "…", "spec_refs": ["§5"]}
  ],
  "tasks": [
    {"id": "ready-policy", "epic": "policy-core", "title": "…", "module": "policy",
     "size": "M",
     "deps": [{"id": "node-schema", "via": "lib/node.jq validate_node"}],
     "context": "…",
     "criteria": ["`bash scripts/check.sh` passes", "…"],
     "scope": ["plugins/delivery-loop/scripts/lib/ready.jq"]}
  ]
}
```

- JSON, not YAML, so it is `jq`-native and needs no `yq`.
- `scope` is recorded now and enforced in v0.3.
- `deps[].id` may name a task in this plan, or an existing node (`"#42"` on the
  github backend, or a local id).

### 8.2 `plan.sh lint <file>`

Exits 1, listing every error, when any of the following holds. GC34 has one fixture
per bullet.
- the schema or field types are invalid;
- ids are duplicate or malformed;
- a dep is unresolved;
- the graph has a cycle (named in the error);
- a dep has no `via` (plan files require it; legacy backend edges do not);
- a `module` is not in `MODULES ∪ {infra, docs}`;
- a size is not S/M/L;
- `criteria` is empty;
- two plans in `PLANS_DIR` share a `target_branch` but give different `promote_to`.

`size: "L"` produces a warning, not an error. `L` stays a legal "split me" placeholder.

### 8.3 `plan.sh apply <file>`

Idempotent: it runs lint first, then creates whatever is missing and never deletes
anything (GC35).

- **Idempotency key.** A node's `plan_ref` is `<plan>/<id>`. On github it is stored
  as a `Delivery-Plan: <plan>/<id>` body line.
- **Drift.** An existing node whose title or body differs from the plan is
  **reported, not overwritten**: a `drift: <id> <field>` line on stderr, and exit 0
  (GC54).
- **Order:**
  1. epics;
  2. tasks, in topological order so dep ids resolve;
  3. then one **promote node** per plan, if `promote_to` is set (§9);
  4. then `graph.sh reconcile --fix`.
- On github, tasks are sub-issues of their epic issue and carry native blocked-by
  links (GC36).
- **Composed-artifact validation.** Before any write, apply renders each node it
  would create exactly as the backend's `create` writes it (github: the issue body,
  in both the native-relations and the gh < 2.94 text-edge forms; local: the stored
  node) and reads it back with that backend's own reader. If the read-back deps,
  epic, target_branch, plan_ref or promote_to differ from the plan (on github also
  an epic checklist, or anything `graph.sh migrate` would plan), apply exits 1
  naming the node and field, and writes nothing. Lint's per-string marker check
  is a fast first pass; this check covers what composing adds (joined lines, list
  items) and every form the reader accepts.
- **Missing target branch.** If `target_branch` doesn't exist on the remote, apply
  creates it from `origin/<promote_to or BASE_BRANCH>` and pushes it, printing the
  exact `git push` first (GC53). This is the only branch-creating step.

### 8.4 `plan.sh render <file>`

Prints a Mermaid `flowchart TD`:
- one node per task, labeled `id: title [module/size]`;
- one edge per dep, labeled with `via`;
- epic subgraphs;
- the promote node (GC37).

`decompose` dry-run prints the table plus the render, so backlog approval reviews
the graph itself.

### 8.5 `decompose` flow

1. **Dry-run.** Write `PLANS_DIR/<plan>.plan.json` to the working tree (uncommitted),
   then lint and render it. Print the table and the Mermaid graph, then stop.
2. **`--create`.** Only after approval: commit the plan file (to the current branch,
   or by PR when the repo requires it), then run `plan.sh apply`.

## 9. Branch flow and promotion

- **Targets.** Each node has a `target_branch` (§4.1), default `BASE_BRANCH`.
  `task-worktree.sh` forks from `origin/<target_branch>`, `next-task` and
  `patch-task` catch up with it by **merging** `origin/<target_branch>` into the
  task branch (never rebasing, never force-pushing; F2), and `forge.sh pr-create
  --base <target_branch>`.
- **Missing target.** If the target is missing at worktree time, the script exits 1
  with an error that names `plan.sh apply` (GC38).
- **Merge methods.** Task PRs merge with `TASK_MERGE_METHOD` (default `squash`).
- **Promote node** (`kind: "promote"`), created by `plan.sh apply`:
  - `deps` = the plan's **epics**, not its tasks. That keeps a large plan under
    GitHub's 50-blocker cap (§6.2). Epics become `done` through
    reconcile rule 7.
  - It carries `target_branch` (T) and `promote_to` (P).
  - `next-task` never claims it: `ready.jq` admits only `kind=="task"`.
- **Promote action.** When a promote node's deps are all `done`, `tick-plan`
  emits `promote` for it (GC19). The tick runs `promote.sh <id>`, a deterministic
  script that takes no model judgment:
  1. Claim the node (actor `promote`).
  2. If `git diff --quiet origin/P origin/T` (identical trees), mark the node `done`
     with the note `nothing to promote` (GC49).
  3. Otherwise create a fresh worktree of `origin/T` and run `PROMOTE_GATE_CMD`
     (default `GATE_CMD`).
  4. If it is red: set `needs_human`, comment with the failing output, run
     `NOTIFY_ESCALATE_CMD`, release the claim, and exit 1 (GC50).
  5. If it is green:
     - open a PR with head T, base P, the title `Promote T → P`, a body listing the
       plan's done tasks, and `Delivery-Task: <promote id>`. As implemented (E4),
       it is created with `--label agent-authored`, which makes it an agent PR
       to reconcile (rules 3 and 4); an open PR already on head T into P is
       reused instead;
     - set the node to `in-review` (GC51).
- **Merging a promotion PR.**
  - A human merges it, with `PROMOTE_MERGE_METHOD` (default `merge`, which keeps
    ancestry).
  - **Never auto-merged in v0.2, even under `--auto-merge`** (GC39). Promotion has
    the largest blast radius in the loop.
  - Reconcile marks the node `done` when the PR merges.
- **Out of scope.** Keeping T in sync with P while work is in flight (merging P back
  into T) stays a human operation in v0.2. A conflicting promotion PR escalates.

## 10. Skill changes

| Skill | Change |
|---|---|
| `delivery-tick` | Reconcile (`graph.sh reconcile --fix`) → `tick-plan.sh [--parallel N] [--auto-merge]`. Merge actions run via `tick-merge.sh <pr> <sha>`. It re-reads the PR and re-applies the merge rule from §5. It exits 1 without merging if the PR is no longer eligible, for example because the head moved or checks went red (GC52). Otherwise it merges via `forge.sh pr-merge --method $TASK_MERGE_METHOD --sha`, then reconciles. As implemented (E4, E4b), it also runs `GATE_CMD` on the **merged result** (a fresh worktree of `origin/<base>` with the head merged in, config keys unset so the tree's own conf governs) and refuses if the base moved meanwhile. A red or conflicting merged result is a structured outcome on stdout: a `rebase` action for the tick to dispatch, or, at the patch budget, its own escalation (needs-human, a `MERGE-NEEDS-HUMAN:` comment, `NOTIFY_ESCALATE_CMD`) reported as `{pr, id, result: "needs-human", reason}`. Promote actions run via `promote.sh`. Agents are dispatched only for `patch`/`rebase`/`review`/`start`. The prose priority rules are deleted and replaced by "execute the plan's actions in order". |
| `next-task` | `graph.sh ready`/`claim`/`show --format md`/`transition`. The PR goes through `forge.sh pr-create --base <target_branch>`, with a body carrying `Delivery-Task:` and, on the local backend, the full task contract. |
| `review-task` | Reads the contract via `graph.sh show`, PR state via `forge.sh pr-view`/`pr-diff`. Posts via `forge.sh pr-review --sha <head_sha>` and verifies via `pr-reviews`. Verdict of record: `graph.sh transition`. |
| `patch-task` | `forge.sh pr-view`/`pr-comments`/`ci-failures`. Catches up with `target_branch` by **merging** `origin/<target_branch>` into the task branch, never rebasing, and pushes plainly, **never force-pushing** (F2; the tick's `rebase` action is carried out the same way). Iteration counter unchanged (a PR comment). |
| `deliver-task` | Passes node ids, not issue numbers. Otherwise unchanged. |
| `decompose` | §8.5. |
| `task-status` | `graph.sh list` + `forge.sh pr-list` → board. `--graph` prints Mermaid. `--reclaim` → `graph.sh reconcile --fix`. |
| `init` | Asks for or detects `GRAPH_BACKEND` and `FORGE`. The local backend skips the graph labels and creates `STATE_DIR`. Checks forge auth via `forge.sh whoami`, then ensures the forge PR labels (`agent-authored`, `needs-human`) through `forge.sh label-ensure` on every forge and both backends. gh is required only when either seam is github. Its repo-settings advice keeps merge commits **enabled**, because promotion merges with `PROMOTE_MERGE_METHOD=merge`. v0.1.4 advised `--enable-merge-commit=false`. |
| `author-spec` | Board reads via `graph.sh`. Docs-review verdict via `forge.sh pr-review <pr> comment --sha <head> --body-file F`. As implemented (F3), the body's first line is the plain-text `Docs-review verdict: APPROVE` / `Docs-review verdict: REQUEST_CHANGES`, never a `## … verdict:` heading: every adapter heads the comment `## Adversarial review — verdict: COMMENT` and appends `Reviewed-Head:` (github and gitea post it as a formal COMMENT review, gitlab as a plain note; gitlab refuses a `comment` whose heading names another verdict). |
| `author-styleguides` | No change. |

## 11. Configuration

New keys. Each follows `CLAUDE.md`'s four-place rule:
1. `lib/config.sh`: `_DL_VARS`, the `:` default, and the `export` list.
2. The `delivery-init.sh` scaffold.
3. The README table.
4. Any skill that reads the key.

It also touches two further places: `delivery-config.sh`, which prints keys
explicitly, and the design spec §2.2 table. **All of them land in one task (A2)**,
because `config.sh`, `delivery-init.sh`, `delivery-config.sh` and the README are hub
files.

| Key | Default | Meaning |
|---|---|---|
| `GRAPH_BACKEND` | `github` | `github` \| `local`. |
| `STATE_DIR` | (empty → `<git-common-dir>/delivery`) | Local backend store. |
| `LOCK_STALE_SECONDS` | `120` | Local lock break threshold. |
| `LIST_LIMIT` | `5000` | github backend fetch ceiling; reaching it is an error, never a silent truncation. |
| `FORGE` | `github` | `github` \| `gitlab` \| `gitea`. |
| `FORGE_URL` | (derived from origin) | API base host, e.g. `https://gitlab.example.com`. |
| `FORGE_REPO` | (derived from origin) | `owner/repo` or GitLab `group/subgroup/project`. |
| `PLANS_DIR` | `docs/plans/` | Where plan files live. |
| `TASK_MERGE_METHOD` | `squash` | Task PR merge method. |
| `PROMOTE_MERGE_METHOD` | `merge` | Promotion PR merge method. |
| `PROMOTE_GATE_CMD` | (empty → `GATE_CMD`) | Gate run on the target branch before a promotion PR. |

Environment only, never in `.claude/delivery.conf`:
- `GITLAB_TOKEN` / `GITEA_TOKEN`: forge auth.
- `GH_REVIEW_TOKEN` / `GITLAB_REVIEW_TOKEN` / `GITEA_REVIEW_TOKEN`: the optional
  reviewer identity (§7.3).
- `LOCK_WAIT_SECONDS` (default 30): the local lock wait (§6.3).

**`delivery-config.sh --check`** validates the combination and exits 1 with a
message:
- `GRAPH_BACKEND=github` requires `FORGE=github` (GC40);
- unknown backend or forge values are rejected, listing the valid ones (GC41);
- a gitlab/gitea forge with an unset token is rejected (GC59).
- the jq on `PATH` must be jq ≥ 1.6, excluding 1.8.2 (upstream jqlang/jq#3597,
  which mis-links nested module includes). jq < 1.6 and exactly 1.8.2 (including
  `1.8.2-dirty`) are rejected; the message names the bug and the remedy (1.8.1, or
  1.8.3 or later). A version string that does not parse as a release is accepted
  without a message (Alpine's jq 1.6 build reports `jq-master-…`). The gate's
  bash 3.2 container stage keeps its jq < 1.8 pin, and a jq 1.6 stage re-runs the
  unit tests on the floor (#79).
  Deferred follow-up (#62): once jq 1.8.3 ships, or if 1.8.2 must be supported,
  list full include chains (leaves last) at every nested-module call site, and
  add a gate run under jq 1.8.x that actually calls into each module.

`graph.sh`, `forge.sh`, `tick-plan.sh`, `plan.sh` and `promote.sh` each run the
check once at start-up, and exit 1 on an invalid combination before doing any I/O
(GC59).

## 12. Golden cases

Fixtures live in `plugins/delivery-loop/scripts/tests/fixtures/`. A compound case may
have assertions owned by different tasks: for example, GC2's "not ready" belongs to
A4, its reconcile warning to A5. The cutline (§17) names, per task, the test file and
the case assertions it owns.

**Policy:**

| # | Given | Expect |
|---|---|---|
| GC1 | task, all deps `done`, no claim, size S | in `ready` |
| GC2 | dep `cancelled` (github: CLOSED + NOT_PLANNED) | not ready; reconcile stderr `blocked on cancelled dep <id>` |
| GC3 | size L | never ready |
| GC4 | `needs_human`, deps done, status blocked | not ready; reconcile emits no `blocked → ready` |
| GC5 | 4 ready tasks varying started-epic/unblocks/size/age | order = v0.1.4 order (fixture copied from v0.1.4 output) |
| GC6 | deps A→B→A | lint error names the cycle; reconcile warns `cycle:`; neither ready |
| GC7 | dep on nonexistent id | lint error; at runtime not ready + `unknown dep` warning |
| GC8 | `transition` ready→approved | exit 2, store unchanged |
| GC9 | github issue CLOSED+COMPLETED / CLOSED+NOT_PLANNED | normalized `done` / `cancelled` |
| GC10 | github list returns exactly `LIST_LIMIT` items | exit 3, message names `LIST_LIMIT` |
| GC11 | body `Depends-on: #3`, native blockedBy #3 and #4 | `deps` ids `["3","4"]` |
| GC42 | approved node X, target `release/x` (not the default branch); merged agent PR with `Delivery-Task: X`, base `release/x` | reconcile record X → `done`; the github backend closes the issue `completed` with a comment naming the PR |
| GC43 | node `claimed`; open agent PR with its `task_id` | reconcile record `claimed → in-review` |
| GC69 | open agent PRs for a `ready` node, a `blocked` node whose deps are done, and a `ready` node with an unmet dep; a `ready` node with only a non-agent PR | reconcile records `ready → in-review`, `blocked → in-review`, `ready → in-review` (no `blocked → ready` or `ready → blocked` first); none for the non-agent PR |
| GC44 | human claim idle 73h, `pinged_at` null / set | exactly one `ping` record / none; never released |
| GC45 | epic with children `done` + `cancelled`, one of them linked only through the epic's `- [ ] #N` checklist (github fixture) | epic → `done`; the checklist-only child counts toward completion, and its own `epic` stays null (parity) |
| GC47 | `transition <id> cancelled` with `--actor agent` / `--human ann` | exit 2, unchanged / `cancelled` |
| GC65 | reconcile produces a fix record that the transition table rejects (no rule emits one for a well-formed board since rule 5 skips closed nodes, so the test offers a `done` node's reclaim to the validation step directly) | warning on stderr, record not applied, other records applied |
| GC61 | `task-queue.sh` against the GC5 github fixture | stdout byte-identical to the captured v0.1.4 output |
| GC68 | github fixture: task T with `Depends-on: #A`, A an unlabelled CLOSED (`COMPLETED`) issue; task U with `Depends-on: #B`, B an unlabelled OPEN issue; task V with `Depends-on: #D`, D an unlabelled CLOSED (`NOT_PLANNED`) issue; an unlabelled issue C that nothing references | A, B and D normalize to `kind:"external"` (`done` / `blocked` / `cancelled`) and C is not emitted; T is in `ready`; U and V are not ready (§2 exception 1); reconcile stderr `V: blocked on cancelled dep D` (GC2), and no `unknown dep` warning and no fix record for A, B or D |
| GC71 | github fixture (§2 exception 6): issue X labelled both `task` and `epic`, open, size S, no deps, unclaimed; ready task T (size S, `unblocks` 0) with body `Part of epic #X`, and a CLOSED (`COMPLETED`) task C with body `Part of epic #X`; ready task U (size S, `unblocks` 0, no epic) created before T; issue Y labelled both `task` and `epic` whose only child, a task with body `Part of epic #Y`, is CLOSED | X and Y normalize to `kind:"task"` with `checklist: []`; X is in `ready`; T has `started:false` and U precedes T (v0.1.4 put T first); reconcile emits no `→ done` record for X or Y (v0.1.4 auto-closed Y) |
| GC72 | node X `ready` (a human reopened it) whose merged agent PR P into X's target is in `applied_prs`, and a dependent `blocked` on X; the same board with `applied_prs: []`; then a newer merged PR Q not in `applied_prs`; github: comments `AUTO-CLOSE: PR #12 …`, `AUTO-CLOSE: PR #9 …`, `AUTO-CLOSE: PR #12 …`, `AUTO-CLOSE: epic …` | no record for X or the dependent / X → `done` and the dependent → `ready` / X → `done` naming Q; github `applied_prs` `[9,12]` (`[]` with no such comment); local: the same from journal `comment` events (`AUTO-CLOSE: PR #12`, `… #7 merged`, `… #12`, `… #30`, with a torn line and a NUL line beside the markers, and non-markers `… #0`, `… #x9`, `re: AUTO-CLOSE: PR #99`, a `transition` event with that body) → `[7,12,30]`; `create`/`update` refuse `applied_prs` and stored nodes carry none |
| GC73 | stale (> 4h) agent claims, no open PR, on `in-review` (its PR closed unmerged), `changes-requested`, `approved` and `ready` (a live `CLAIM`, no assignee) nodes; controls: an `in-review` node with an open PR, a fresh agent claim, a human claim | one `RECLAIMED` record each, `→ ready` with the claim cleared; no record for the controls; with `needs_human` set, none |
| GC77 | (a) reconcile: `approved` tasks with an open agent PR whose `approved_at_head` is false (one with three PRs, one `needs_human`, one whose head carries only a request-changes verdict: `reviewed_at_head` true); controls: a PR approved at its head, a non-agent PR, a closed PR, `in-review` and `changes-requested` nodes. (b) tick-plan, `--auto-merge`: approved PRs, one with no verdict at its head, one with only a request-changes verdict at its head, one conflicting; then the rebase's new head. (c) `graph.sh reconcile --fix` over such a board, on the github backend (write shim) and on the local backend | (a) one `approved → in-review` record per task (lowest PR number), none for the controls; legal for actor `reconcile` only. The reason states the cause: `PR #<n> head moved to <sha7> since its approval` when the latest approval names another head, `PR #<n> has no approve verdict at its current head <sha7>` otherwise (an approval with no verdict, an approve superseded by a comment verdict, a trailer differing from the head only in case; and, through each adapter's own normalization, a PR approved at an older head whose approve at the current head was dismissed (github, gitea) or revoked (gitlab)). A head whose latest verdict is a request-changes is GC78's. (b) no `merge` and no `rebase` for either head that lacks an approve, a `waiting` line `… is approved, but no approve verdict stands at its head <sha7>: awaiting reconcile` each; after the rebase: no `merge`, reconcile → `in-review`, the next plan emits `review` at the new head, and `merge` only once that head is approved. (c) the record is applied: the head-moved node ends `in-review` on both backends, a node approved at its head stays `approved`, and a second pass plans nothing. Parity: both backends plan the same record (board F3) |
| GC78 | (a) reconcile: tasks with an open agent PR whose `verdict_at_head` is `request-changes`: `in-review` (the stall), `approved` with the approve at that same head, `approved` at an older head, one with three PRs, one `needs_human`; controls: a `claimed` node, a `changes-requested` node, a comment and an approve verdict at the head, a non-agent PR, a closed PR, a promote node. (b) tick-plan, `--auto-merge`: `approved` PRs whose approve at the head was followed by a request-changes, or by a comment verdict, at that same head, or was revoked (`reviewed_at_head` true, `verdict_at_head` null); an `in-review` PR with a request-changes at its head. (c) `graph.sh reconcile --fix`, then `tick-plan.sh`, over such a board on the github backend (write shim) and on the local backend | (a) one `→ changes-requested` record per task, reason `PR #<n> has a request-changes verdict at its head <sha7>` (lowest PR number); the `claimed` node goes `in-review` (rule 4) and to `changes-requested` on the next pass; none for the other controls; `approved → changes-requested` is legal for actor `reconcile` only. (b) no `merge` and no `rebase` for a superseded or revoked approve, with or without `auto_merge`, a `waiting` line each; after reconcile the plan emits `patch` for both request-changes PRs, the comment head and the revoked head are back `in-review`, and the same plan emits `review` for the revoked head (reason `in review, no standing verdict at head <sha7>`), with no `waiting` line for it; the comment head is GC80's (not reviewed, waiting on a human); an `in-review` head with a standing approve or request-changes is not reviewed. (c) the records are applied: each request-changes node ends `changes-requested` on both backends and the following plan emits `patch` for each; a node whose approve a comment verdict superseded, and one whose approving review was dismissed, end `in-review`, and that plan emits `review` for the dismissed one only (the comment head is GC80's); a PR refused and then approved at one head stays `approved` and merges, and once GC80's flag is applied a further pass plans nothing |
| GC79 | (a) reconcile: `in-review` tasks whose open agent PR is approved at its head (`approved_at_head` true): the stall, one with two such PRs, one `needs_human`; controls: a task with one PR approved and one with no verdict, a task with an approve on one PR and a request-changes on another, a `claimed` node, an `approved` and a `changes-requested` node, a head with no verdict, a non-agent PR, a closed PR, a promote node. (b) tick-plan, `--auto-merge`: an `in-review` PR with a standing approve at its head, beside an approved one. (c) `graph.sh reconcile --fix`, then `tick-plan.sh --auto-merge`, over such a board on the github backend (write shim) and on the local backend | (a) one `in-review → approved` record per task, reason `PR #<n> has an approve verdict at its head <sha7>` (lowest PR number); the request-changes task goes `changes-requested` (rule 10); the `claimed` node goes `in-review` (rule 4) and to `approved` on the next pass, where rule 9 sends none of them back; none for the other controls (the mixed task, were it `approved`, would go straight back by rule 9); `in-review → approved` is legal for actors `reconcile` and `agent` (the reviewer) only. (b) before reconcile: no `merge` and no `review` for it, the `waiting` line `… is reviewed at head <sha7>: awaiting its verdict transition`; after: `merge` at that head under `auto_merge`, `… is approved: awaiting a human merge` without. (c) the record is applied: the node ends `approved` on both backends and the following plan emits `merge` for its PR |
| GC80 | (a) reconcile: `in-review` tasks with an open agent PR whose `verdict_at_head` is `comment`: one PR, three PRs (two with a comment verdict), one beside a PR approved at its head; controls: a `needs_human` node, a task with a request-changes on another PR, an `approved` node, a `claimed` node, a head with no verdict, a head whose only verdict was dismissed, a `changes-requested` node, a non-agent PR, a closed PR, a promote node. (b) tick-plan: an `in-review` PR whose latest verdict at its head is a comment, beside a head with no verdict, a head whose only verdict was dismissed, and an `approved` PR whose approval was revoked. (c) `graph.sh reconcile --fix`, then `tick-plan.sh`, twice, over a board with an `in-review` comment head and an `approved` node whose approve a comment verdict superseded, on the github backend (write shim) and on the local backend; the backends' `reconcile` primitive on a `flag` record | (a) one `flag` record per task (`from == to == in-review`), reason `REVIEW-NEEDS-HUMAN: PR #<n> has only a comment verdict at its head <sha7>. …` (lowest PR number); the request-changes task goes `changes-requested` (rule 10); the `approved` node goes `in-review` (rule 9) and the `claimed` node `in-review` (rule 4), and both are flagged on the next pass, which plans nothing for the nodes flagged before; none for the other controls; a flag cleared while the comment verdict still stands is flagged again. (b) no plan emits `review` for the comment head: before the flag its `waiting` line is `… has only a comment verdict at its head <sha7>: awaiting a human (reconcile flags it needs-human)`, after it `<id> needs-human`; the no-verdict, dismissed and revoked heads are reviewed as in GC78. (c) the `in-review` node is flagged by the first pass (github: the `needs-human` label and one comment carrying the reason; local: `needs_human` true, a `transition` event and one `comment` event), the superseded one goes `in-review` and is flagged by the second, a third pass plans nothing, and each node carries exactly one such comment; a `flag` record with `from != to` is refused (exit 1), one for a node already `needs_human` exits 4 with nothing written, and on github a failed label edit posts no comment and leaves the node unflagged, while a comment that fails after the label exits 6 naming the reason to post, and through `graph.sh reconcile --fix` that pass exits 1, runs `NOTIFY_ESCALATE_CMD` once, and the following pass neither notifies nor comments; `reconcile --fix` runs `NOTIFY_ESCALATE_CMD` once per flagged node on both backends (a failing command is reported and the pass still exits 0), and neither a pass that flags nothing nor a run without `--fix` runs it |
| GC81 | (a) reconcile: an `in-review` task whose open agent PR carries, per adapter, an APPROVE or a REQUEST_CHANGES verdict at its head by an untrusted author (§4.2); an `approved` task whose only approve at the head is untrusted; controls: the same verdicts by a trusted author. (b) tick-plan over the PR the github adapter normalizes from an untrusted APPROVE or REQUEST_CHANGES comment at the head, node `in-review`, and `approved` under `auto_merge`; controls: a trusted APPROVE | (a) no record for the untrusted verdicts (rules 10, 11 and 12 plan nothing); the `approved` task goes back to `in-review` (rule 9); the controls get rule 11's and rule 10's records. (b) `review` for that PR (`in review, no verdict at head <sha7>`) and never `merge`; the trusted control is not reviewed again, and merges when `approved` |

**Tick plan:**

| # | Given | Expect |
|---|---|---|
| GC12 | serial; one changes-requested PR, one review-pending PR, one ready task | `[patch]` |
| GC13 | `--parallel 3`; one changes-requested PR (module c); ready tasks in modules a, a, b | patch + starts for a and b; second a skipped; each PR in at most one action |
| GC14 | cap reached, counting an approved-unmerged PR | no `start` |
| GC15 | `--auto-merge`; A approved+clean+`success`; B approved+conflicting; C approved+clean+`none` | `merge A`, `merge C`, `rebase B` |
| GC16 | approved+conflicting PR with `patch_iteration` 3 | no rebase; listed in `waiting` |
| GC17 | `--parallel` / `--parallel x` / `--parallel 20` / `--parallel 1` | mode parallel N=3 / 3 / 16 / serial |
| GC18 | two ready tasks, same module, different `target_branch` | both started (parallel 2) |
| GC19 | promote node whose epics are all done, no open promotion PR / same with `needs_human` set | `[promote <id>]` / no promote action, listed in `waiting` |
| GC20 | nothing actionable | `actions: []`, `waiting` names the reason |
| GC39 | `--auto-merge`; open promotion PR, clean+success | no `merge` action for it; `tick-merge.sh` on it exits 1 |
| GC62 | changes-requested agent PR at `patch_iteration` 3 | `patch` action is emitted (the patcher escalates) |
| GC70 | (a) claim-less, module-less `ready` node with an open agent PR, plus a free ready task; (b) `--auto-merge`; two approved clean PRs for one task, and an approved clean PR whose `base` differs from its node's `target_branch` | (a) no `start` for the node (listed in `waiting`), the free task starts; (b) one `merge`, the lower PR number; no `merge` for the off-base PR; both listed in `waiting` |

**Local backend:**

| # | Given | Expect |
|---|---|---|
| GC21 | 8 concurrent `graph.sh claim X` | exactly one exit 0, seven exit 1; one `claim` event |
| GC22 | (a) lock with a dead pid on this host, older than `LOCK_STALE_SECONDS`; (b) a live lock and `LOCK_WAIT_SECONDS=2`; (c) two concurrent breakers of one stale lock, plus a third process that acquires in between; (d) a lock dir with no `owner` | (a) broken, one `lock-broken` event; (b) exit 75; (c) exactly one `lock-broken` event, and the third process's lock survives; (d) treated as live |
| GC23 | a write completes | no `*.tmp.*` files remain; every epic file parses |
| GC24 | agent claim older than 4h, no PR | reconcile record `RECLAIMED`; local: node `ready` + `reclaim` event |
| GC25 | forge fixture: PR merged with `Delivery-Task: x` | x `done`; dependent → `ready` |
| GC26 | board F in github fixture shape and local store shape | byte-identical `graph.sh ready` and `tick-plan.sh` output |
| GC27 | claim from worktree A | visible from worktree B (same `STATE_DIR`) |

**Forge:**

| # | Given | Expect |
|---|---|---|
| GC28 | captured or doc-derived responses per adapter (open/merged/closed; conflict; checks pass/pending/fail/none; a `Reviewed-Head:` verdict) | normalized §4.2 PRs equal the expected fixtures, `reviewed_at_head`, `approved_at_head`, `verdict_at_head` and `approved_head_sha` included; per adapter, a request-changes, comment or dismissed verdict at the head gives `reviewed_at_head` true and `approved_at_head` false |
| GC29 | fixture: formal review rejected as self-review (gitlab: no request-changes endpoint, so always a note) | comment-form fallback, `{posted:true, form:"comment"}`, body ends `Reviewed-Head: <sha>` |
| GC78 | per adapter, verdict lists at one head: approve then request-changes, request-changes then approve, across formal reviews and comment-form verdicts, listed out of order, a comment verdict after an approve, a dismissed review after a standing verdict, one instant for both, an undated verdict, a verdict naming another head; gitlab: an APPROVE note followed by its author's `unapproved this merge request` system note, by another user's, preceded by one, followed by a new APPROVE note, and a human note with that text | `verdict_at_head` is the latest verdict naming the head and `approved_at_head` is true only when that is an approve; a dismissed entry is skipped; a tie or an undated verdict never favours the approve; `approved_head_sha` is the head itself while approved there, else the latest approval's head, a dismissed or revoked one included (an older approve at another head does not outrank a dismissed or revoked approve at the head; a dismissed review headed as a request-changes verdict is no approval); gitlab: the revoked note does not count (`pr-reviews` lists it as `dismissed`), the other four stand |
| GC81 | per adapter, at one head: an APPROVE and a REQUEST_CHANGES by an untrusted author (github: each association but `OWNER`/`MEMBER`/`COLLABORATOR`, and a missing or null one; gitlab: a non-member, a Reporter, a blocked member, a member answer without `access_level`; gitea: permission `read`/`none`, an unknown user), alone, after a trusted verdict, and at the head while a trusted approve names an older one; the same verdicts by a trusted author and by the authenticated account; an author with no login or id; a trust lookup refused (401/403), and one that fails (500, transport); `GET /user` failing; a `Patch iteration: 3/3` comment by an untrusted author on a PR whose trusted iteration comments reach 2/3, and the same comment by a trusted author | an untrusted verdict changes none of `reviewed_at_head`, `verdict_at_head`, `approved_at_head`, `approved_head_sha`: an untrusted APPROVE at the head leaves `approved_at_head` false, an untrusted REQUEST_CHANGES leaves `verdict_at_head` null, and neither supersedes a trusted verdict; the trusted ones count; `pr-reviews` lists every entry with `trusted`; a refused lookup is untrusted (exit 0, one stderr note); a failed one exits 1 with no PR printed (github: an unreadable authenticated login is untrusted, exit 0); the untrusted iteration comment leaves `patch_iteration` at 2, the trusted one makes it 3 |
| GC30 | `pr-merge --sha` with a stale sha | exit nonzero, no merge request sent (dry-run log) |
| GC31 | `FORGE_DRY_RUN=1 FORGE=gitlab forge.sh pr-create …` | prints `POST /api/v4/projects/<enc>/merge_requests` + body with source/target/title; with `--label L`, `labels` too (gitea: the resolved ids; github shim: `gh pr create … --label L`) |
| GC32 | two-page list fixture | all PRs from both pages |
| GC33 | PR whose body only *mentions* `#12`; PR with `Delivery-Task: 12` | `task_id` null / `"12"`; reaper sees the second as #12's open PR and does not reclaim |
| GC46 | 5 PRs, each carrying exactly one linkage form (trailer; `Closes #7`; `task/x--s` head; `task/7-s` head; none) plus one carrying both a trailer and `Closes` | `task_id` per §4.3 precedence; the trailer wins |
| GC57 | forge reports mergeability as computing on 3 polls | `mergeable:"unknown"`; tick-plan emits no merge |
| GC58 | `*_REVIEW_TOKEN` set | dry-run request carries the review token; `form:"formal"` |
| GC63 | github `pr-merge` where the post-merge re-read shows `state:open` with auto-merge enabled (gh shim) | `gh pr merge --disable-auto` invoked; exit 1 |
| GC67 | merged-PR feed with `--since T`: fixtures with PRs merged before and after T, plus a closed-unmerged PR (gitea) | only PRs merged at or after T; github shim called with `--search "merged:>=T"`; gitea stops paging once `updated_at < T` |
| GC76 | gitea curl shim: an open PR reading `mergeable:false` then `true`; one reading `false` on every read; one reading null then `false` | `clean` after 1 re-read; `conflicting` after 3 re-reads (4 GETs, backoff 2/4/6 s); `unknown` (never `clean`) |

**Plans, branches, init, config:**

| # | Given | Expect |
|---|---|---|
| GC34 | valid plan / one fixture per §8.2 error bullet / a `size: "L"` task | pass / exit 1 naming that error / exit 0 with an `L` warning |
| GC35 | `apply` twice (local); then a second plan reusing an id | second run creates 0 nodes; id reuse → exit 1 |
| GC36 | `apply` (github, gh shim) | epic issue, tasks created with `--parent` and `--blocked-by` |
| GC37 | `render` on the GC34 valid plan | Mermaid with one labeled edge per dep |
| GC38 | `task-worktree.sh` on a node whose target branch is missing | exit 1, message names `plan.sh apply` |
| GC48 | `graph.sh migrate` twice (gh shim); an issue needing 51 blockers | first run adds native edges and leaves `Depends-on:` text in the body; second run issues 0 edits; exit 1 naming the issue |
| GC64 | github issue whose `blockedBy.totalCount` (3) exceeds the returned `nodes` (2) | backend re-reads it via `gh issue view --json blockedBy`; `deps` has 3 ids |
| GC74 | github issue with 105 comments, its `AUTO-CLOSE: PR #77` marker the 103rd, a `STALE-CLAIM-PING` the 104th and a `RECLAIMED` (voiding an early `CLAIM`) the 105th; issues with exactly 100 and with 99 comments | `gh issue list` returns the first 100 only; the 105- and 100-comment issues are re-read via `gh issue view --json comments`, the 99-comment one is not; `applied_prs` `[77]`, `pinged_at` the 104th comment's time, `claim` null; `list` and `show` emit the same node |
| GC75 | github fixture, `BASE_BRANCH` = the default branch: task X `ready` (a human reopened it) and a dependent `blocked` on X; merged agent PR P, base the default branch, that closed X through GitHub's closing keyword (closed-by-PR evidence for P on X, no `AUTO-CLOSE` comment) | X's `applied_prs` contains P; reconcile emits no record for X or the dependent |
| GC66 | local `graph.sh create` without an id in epic `auth` holding `auth-1`, `auth-7` | new id `auth-8` |
| GC49 | promote node, identical trees | `done`, note `nothing to promote`, no PR |
| GC50 | promote node, red `PROMOTE_GATE_CMD` | `needs_human`, claim released, no PR, exit 1 |
| GC51 | promote node, green gate | PR head T base P, body contains `Delivery-Task: <id>`; node `in-review` |
| GC52 | `tick-merge.sh <pr> <sha>` when the head moved / checks became `failure` | exit 1, no merge request |
| GC77 | `tick-merge.sh <pr> <sha>` on an `approved` node whose PR is clean and green but has `approved_at_head: false`: one whose only verdict names an older head, and one approved at an older head whose current head carries only a request-changes verdict | each: exit 1, no merge request, no gate run; the node stays `approved` for reconcile (rule 9; rule 10 for the request-changes head) |
| GC78 | `tick-merge.sh <pr> <sha>` on an `approved` node whose PR is clean and green and carries an approve and then a request-changes verdict at its current head | exit 1, no merge request, no gate run; the node stays `approved` for reconcile rule 10 |
| GC81 | `tick-merge.sh <pr> <sha>` on an `approved` node whose PR is clean and green and whose only approve verdict at its current head is by an untrusted author (github shim: `authorAssociation` `NONE`) | exit 1, no merge request, no gate run; the node stays `approved` for reconcile (rule 9) |
| GC53 | `apply` with a missing target branch (git shim) | prints, then runs, `git push origin origin/<P>:refs/heads/<T>` |
| GC54 | `apply` where an existing node's title differs | `drift: <id> title`, node unchanged, exit 0 |
| GC55 | worktree for id `ready-policy`; an existing dir `task-ready-policy-extra--x`; numeric id 12 with a legacy dir `task-12-old` | creates `task-ready-policy--<slug>` (no false match); reuses `task-12-old` |
| GC56 | gh shim reporting 2.93.0 | text edges only, one warning line |
| GC59 | `FORGE=gitlab`, `GITLAB_TOKEN` unset; each of `graph.sh`, `forge.sh`, `tick-plan.sh`, `plan.sh`, `promote.sh` under an invalid config | `--check` exit 1; every entry point exits 1 with no backend/forge call (shim log empty) |
| GC40 | `GRAPH_BACKEND=github FORGE=gitlab GITLAB_TOKEN=x` | `--check` exit 1 |
| GC41 | `GRAPH_BACKEND=sqlite` | `--check` exit 1, lists `github local` |
| GC60 | `delivery-init.sh` with `GRAPH_BACKEND=local FORGE=gitea GITEA_TOKEN=x` in a temp repo (gh shim fails if called; forge dry-run) | `STATE_DIR` created; zero gh calls; conf scaffold contains every §11 key; printed advice has no `--enable-merge-commit=false` |

## 13. Testing and the gate

- **Discovery.** `scripts/check.sh` discovers `plugins/delivery-loop/scripts/tests/*-test.sh`
  by glob instead of naming files (task A1), so later tasks never edit the gate to
  register a test.
- **The gate stays offline.**
  - github and forge tests use captured or doc-derived JSON fixtures, with `gh` and
    `git` shims placed on `PATH` that record their calls.
  - curl adapters are tested via `FORGE_DRY_RUN`.
  - Live-forge smoke tests are runbook steps, not gate steps.
- **Local-backend tests** run in a throwaway repo under `${TMPDIR:-/tmp}` created by
  the test itself.
- **bash 3.2.** The gate's lint fails on `declare -A`, `mapfile`, `readarray`,
  `${x,,}`, `${x^^}`, `&>>`, `|&` and `coproc` anywhere under
  `plugins/delivery-loop/scripts/`. Empty-array expansion stays guarded under
  `set -u`, as `CLAUDE.md` requires.

## 14. Rollout (informative)

1. **Release branch.** `release/0.2.0` is cut from `main`, and every plan task's
   `target_branch` is `release/0.2.0`.
   - The release branch's `.claude/delivery.conf` sets `BASE_BRANCH=release/0.2.0`
     and `MODULES="policy graph forge plan engine skills"`.
   - Module path ownership (all under `plugins/delivery-loop/scripts/`; the first
     matching row wins):

     | Module | Paths |
     |---|---|
     | `plan` | `plan.sh`, `lib/plan-*.jq` |
     | `policy` | other `lib/*.jq`, `tick-plan.sh` |
     | `graph` | `graph.sh`, `backends/graph-*`, `task-queue.sh`, `claim-task.sh` |
     | `forge` | `forge.sh`, `backends/forge-*` |
     | `engine` | every other script |
     | `skills` | `skills/**` |

   - Each module owns the tests named after its files.
2. **Dogfood bootstrap (H0, before decomposition).** The installed v0.1.4 cannot
   target a non-default branch. `next-task` runs `gh pr create` without `--base`,
   and GitHub's closing keywords only fire on the default branch, so merged task PRs
   would never close their issues. Hence:
   - A small bootstrap PR to `release/0.2.0`, outside the plan:
     - `next-task` passes `--base "$BASE_BRANCH"`.
     - `task-queue.sh --fix` closes an open task as completed when a merged PR into
       `BASE_BRANCH` carries `Closes #N` for it.
     - Both manifests stay `0.1.4`.
   - The operator's runtime install then switches to a **pinned local checkout** of
     `release/0.2.0` at the bootstrap commit: a detached worktree, added as the
     `delivery-loop` marketplace. The loop runs that code while the release branch
     moves under it, and nothing reaches `main`.
   - After G3 merges, the marketplace is switched back to `blakemartz/delivery-loop`.
3. **Test against the release branch.** From a `release/0.2.0` checkout, run
   `CLAUDE_CONFIG_DIR=$(mktemp -d) claude plugin marketplace add ./ && … install …`.
   Then pilot the local backend on a scratch repo against each forge available to the
   operator.
4. **Promotion.** The last task (G3) bumps both manifests to `0.2.0` and restores
   `BASE_BRANCH=main`. A human then opens and merges the promotion PR
   `release/0.2.0 → main` (merge commit), and runs
   `claude plugin tag ./plugins/delivery-loop && git push --tags`.

## 15. Deferred

**v0.3 "gates & learning", to be specced separately:**
- deterministic write-scope check against `scope`;
- gate-tamper guard (diffs to the gate, tests or CI are high-risk);
- holdout `HOLDOUT_CMD`;
- risk lanes for auto-merge;
- structured review verdicts (UNIT/VERDICT/REASON/EVIDENCE/SCOPE);
- a re-plan edge at the patch cap, with fault-side tagging;
- a `lessons.jsonl` learning edge with expiry, and a lesson → styleguide → gate
  promotion ladder;
- `task-status --metrics`;
- stacked dependent tasks via GitHub stacked PRs (`STACK_MODE`).

**Later:**
- local-backend cross-machine sync (a state ref pushed with
  `--force-with-lease=<ref>:<old>` CAS);
- multi-hop promotion (`develop → qa → main`);
- back-merging P into T;
- a no-forge local mode;
- node kinds `human`, `contract`, `join`;
- critical-path ordering;
- a Claude Code `workflows/` implementation of the per-task pipeline.

## 16. Cross-doc alignment

**Design spec** (`agentic_delivery_spec.md`), owned by G1:
- Keep §1–§14 numbering.
- Add §15 Graph backends, §16 Forges, §17 Branch flow & promotion, §18 Plan files.
- Amend:
  - §2/§2.2: the thesis generalized beyond GitHub, and the config table;
  - §5: the transition table replaced by this spec's §5 table;
  - §5.1: precedence includes forge PR state;
  - §6: the tick runs `tick-plan.sh`;
  - §7.1: ready semantics for cancelled deps, plus the started-epic ordering, which
    the v0.1.4 text already omits;
  - §10: the `Delivery-Task:` and `Reviewed-Head:` trailers;
  - §13.2: generalized to every forge.

**Runbook**, owned by G1: local-backend operation, `STATE_DIR` backup
(`graph.sh export`), forge tokens and reviewer tokens, the release-branch workflow,
the promotion step, and keeping merge commits enabled (§7 recommended settings).

**Root README**, owned by G1:
- "How it works" idea 1 generalized beyond GitHub.
- The config table.
- Prerequisites per seam.
- A new "Branch flow" section.
- The recommended `gh repo edit` line no longer passes `--enable-merge-commit=false`.

**Plugin `plugins/delivery-loop/README.md`**, owned by G1: the script inventory.

**Plugin `docs/README.md`**, owned by G1: links to design spec §15–§18.

**`CLAUDE.md`:**
- Done in this PR: the module list, and the release-branch bump exception.
- Owned by G1:
  - "What this is": no longer GitHub-only;
  - the Layout tree: `graph.sh`, `forge.sh`, `plan.sh`, `tick-plan.sh`,
    `promote.sh`, `tick-merge.sh`, `backends/`;
  - "Verify a change": the gate runs every test by glob and the bash-3.2 lint;
  - the config-key list;
  - the four-place rule, which gains `delivery-config.sh`.

**`delivery-init.sh` and the `init` skill:** their repo-settings advice keeps merge
commits enabled. The script is owned by I1, the skill by F3.

**Registration:** this file is `docs/delivery_graph_spec.md`, matched by
`SPEC_SOURCES="docs/*_spec.md"`.

## 17. Decompose-ready cutline

The plan targets `release/0.2.0` and promotes to `main`. Paths are relative to
`plugins/delivery-loop/scripts/` unless they start with `plugins/`, `scripts/` or a
repo-root file. Every task's criteria implicitly include "`bash scripts/check.sh`
passes". On the release branch, no task bumps the version except G3 (`CLAUDE.md`
exception).

| ID | Module | Size | Depends on (via) | Owns (golden-case assertions) and acceptance criteria beyond the gate |
|---|---|---|---|---|
| A1 test-discovery | infra | S | — | `scripts/check.sh` runs every `plugins/delivery-loop/scripts/tests/*-test.sh` via a glob loop; `grep -c -e 'claim-winner-test.sh' -e 'orphan-claims-test.sh' scripts/check.sh` prints `0`; the §13 bash-3.2 lint is in `scripts/check.sh`, and `grep -q 'declare -A' scripts/check.sh` succeeds |
| A2 config-keys | engine | S | A1 (test glob runs `tests/config-check-test.sh`) | every §11 key in `lib/config.sh` (`_DL_VARS`, default, export), `delivery-config.sh`, the `delivery-init.sh` scaffold, the README table and design spec §2.2; `delivery-config.sh --check`; `tests/config-check-test.sh` passes GC40, GC41, GC59 (`--check` part) |
| A3 shapes | policy | S | A1 (test glob) | `lib/node.jq`, `lib/pr.jq` (`validate_node`, `validate_pr`); `tests/shapes-test.sh` accepts the valid node and PR fixtures and rejects 5 malformed ones |
| A4 ready-transitions | policy | M | A3 (`validate_node`) | `lib/graph.jq` (§5 helpers, including `cycles`), `lib/ready.jq`, `lib/transitions.jq`; `tests/ready-test.sh` passes GC1, GC3, GC5, GC8, GC47 and the "not ready" assertions of GC2, GC4, GC6, GC7 |
| A5 reconcile | policy | M | A4 (`lib/graph.jq`, ready predicate) | `lib/reconcile.jq`; `tests/reconcile-test.sh` passes the reconcile assertions of GC2, GC4, GC6, GC7, GC24 (record), GC25 (record), GC42 (record), GC43, GC44, GC45 (record), GC65 |
| A5b reconcile-parity | policy | S | A5 (`reconcile.jq`) | `applied_prs` in §4.1 and `validate_node` (fixtures updated; `backends/graph-github.jq` derives it from `AUTO-CLOSE: PR #<n>` comments); rule 3 skips applied PRs; the §5 stale-claim `reconcile` row from `in-review`/`changes-requested`/`approved`/`ready`; `tests/reconcile-test.sh` passes GC72 and GC73, `tests/graph-github-read-test.sh` passes GC72 (`applied_prs` derivation) and GC74, `tests/graph-local-test.sh` passes GC72 (local `applied_prs` derivation, §6.3), `tests/shapes-test.sh` rejects a node without `applied_prs` |
| A6 tick-plan | policy | M | A4 (ready order), A3 (PR shape) | `lib/tick-plan.jq`, `tick-plan.sh`; `tests/tick-plan-test.sh` passes GC12–GC20, GC39 (plan assertion), GC62, GC59 (`tick-plan.sh` part) |
| D1 forge-github | forge | M | A3 (PR shape), A2 (`FORGE`, `LIST_LIMIT`) | `forge.sh` + `backends/forge-github.sh` (every §7.1 op); `tests/forge-github-test.sh` (gh shim) passes GC28 (github), GC29, GC30, GC32, GC33 (`task_id`), GC46, GC57, GC58, GC63, GC67 (github) |
| B1 graph-github-read | graph | M | A4 (`ready.jq`), A2 (`GRAPH_BACKEND`, `LIST_LIMIT`, `--check`) | `graph.sh` (ready/list/show/export, config check at start) + `backends/graph-github.sh list/show`; `tests/graph-github-read-test.sh` (gh shim) passes GC5 (github fixture), GC9, GC10, GC11, GC44 (`pinged_at` derivation), GC45 (checklist normalization), GC56, GC64, GC59 (`graph.sh` part) |
| B2 graph-github-write | graph | M | B1 (read path), A5 (`reconcile.jq`), D1 (`forge.sh pr-list` + linkage), A4d #51 (`validate_node` and policy accept `external`) | github create/update/link/flag/claim/release/comment, `graph.sh transition`/`claim`/`reconcile --fix`; `task-queue.sh` and `claim-task.sh` become wrappers; the existing claim tests pass unchanged; `tests/graph-github-write-test.sh` passes GC33 (reaper), GC42 (issue closed), GC61, GC68, GC71; `applied_prs` also holds a merged PR that closed the issue through GitHub's closing keyword, from closed-by-PR evidence verified against gh and live issue data to survive a reopen (§4.1, §5 rule 3), and a test passes GC75 |
| B3 graph-migrate | graph | S | B2 (`link`) | `graph.sh migrate`; `tests/graph-migrate-test.sh` passes GC48 |
| D2 forge-gitlab | forge | M | D1 (contract, `forge.sh`) | `backends/forge-gitlab.sh`; `tests/forge-gitlab-test.sh` passes GC28 (gitlab), GC29, GC30, GC31, GC32, GC67 (gitlab), GC59 (`forge.sh` part) |
| D3 forge-gitea | forge | M | D1 (contract, `forge.sh`) | `backends/forge-gitea.sh`; `tests/forge-gitea-test.sh` passes GC28 (gitea), GC29, GC30, GC32, GC67 (gitea), GC76 |
| C1 local-store | graph | M | B1 (`graph.sh` dispatch) | `backends/graph-local.sh`: store, lock, journal, list/show/create/update/link/flag; `tests/graph-local-test.sh` passes GC22, GC23, GC27, GC66, GC44 (`pinged_at` derivation) |
| C2 local-claim-reconcile | graph | M | C1 (store), A5 (`reconcile.jq`), A6 (`tick-plan.sh` for GC26), D1 (`forge.sh pr-list`) | local claim/release/comment/reconcile; `tests/graph-local-claim-test.sh` passes GC21, GC24 (event), GC25 (end to end); `tests/parity-test.sh` passes GC26 |
| E1 plan-lint-render | plan | M | A4 (`lib/graph.jq` `cycles`) | `plan.sh lint`/`render` + `lib/plan-lint.jq`; `tests/plan-test.sh` passes GC34, GC37, the lint assertions of GC6, GC7, and GC59 (`plan.sh` part) |
| E2 plan-apply | plan | M | E1 (lint), B2 (github create/link), C1 (local create/link) | `plan.sh apply`, including the promote node; `tests/plan-apply-test.sh` passes GC35, GC36, GC53, GC54 |
| E3 branch-targets | engine | S | B1 (`graph.sh show`), A2 (config) | `task-worktree.sh <id>` forks from `origin/<target_branch>`, with `task-<id>--<slug>` naming and legacy reuse; `tests/task-worktree-test.sh` passes GC38, GC55 |
| E4 promote | engine | M | E2 (promote nodes), D1 (`pr-create`), A6 (merge rule, promote action), E3 (worktrees) | `promote.sh`, `tick-merge.sh`; `tests/promote-test.sh` passes GC49, GC50, GC51, GC52, GC39 (`tick-merge` refusal), GC59 (`promote.sh` part) |
| I1 init-script | engine | S | A2 (keys), D1 (`forge.sh whoami`), D3 (gitea adapter used by GC60), C1 (`STATE_DIR` layout) | `delivery-init.sh` per §10 `init` row (no `--enable-merge-commit=false`; adds the `promote` label on github; checks git ≥ 2.31 and gh ≥ 2.94 where needed); `tests/init-test.sh` passes GC60 |
| F1 skill-tick | skills | M | A6 (`tick-plan.sh`), E4 (`promote.sh`, `tick-merge.sh`), B2 (`graph.sh reconcile`) | `delivery-tick/SKILL.md` per §10; `! grep -nE -e '\bgh pr ' -e '\bgh issue ' plugins/delivery-loop/skills/delivery-tick/SKILL.md`; `grep -q 'tick-plan.sh' plugins/delivery-loop/skills/delivery-tick/SKILL.md` |
| F2 skill-task-roles | skills | M | F1 (skills serialization), B2, D1, E3 (`task-worktree.sh <id>`) | next/review/patch/deliver-task per §10; `! grep -nE -e '\bgh pr ' -e '\bgh issue ' plugins/delivery-loop/skills/{next,review,patch,deliver}-task/SKILL.md`; `grep -q 'Delivery-Task:' plugins/delivery-loop/skills/next-task/SKILL.md`; `grep -q -- '--sha' plugins/delivery-loop/skills/review-task/SKILL.md` |
| F3 skill-plan-init-status | skills | M | F2 (skills serialization), E2 (`plan.sh`), C2 (local backend), I1 (init script) | decompose per §8.5, task-status `--graph`, init per §10, author-spec via the seams; `! grep -nE -e '\bgh pr ' -e '\bgh issue ' plugins/delivery-loop/skills/{decompose,task-status,author-spec}/SKILL.md`; `! grep -n 'enable-merge-commit=false' plugins/delivery-loop/skills/init/SKILL.md` |
| G1 docs | docs | M | F3 (final skill behavior), I1, B3, D2, D3 | every §16 item owned by G1; a loop over `seq 1 18` asserting each `^## <i>\. ` heading exists in `plugins/delivery-loop/docs/agentic_delivery_spec.md` (exit 1 on the first missing); every §11 key appears in `README.md`; `! grep -n 'enable-merge-commit=false' README.md plugins/delivery-loop/docs/delivery_runbook.md` |
| G3 release | infra | S | G1 (docs final) | both manifests `0.2.0`; `.claude/delivery.conf` has `BASE_BRANCH=main`; `grep -ri lineage plugins/` empty |

---
*Authored 2026-11-08; revised after docs-review round 1 the same day. Decomposition
follows this spec's merge to `release/0.2.0` and the H0 bootstrap (§14); execution
belongs to the delivery loop.*
