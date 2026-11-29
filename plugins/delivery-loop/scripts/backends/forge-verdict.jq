# forge-verdict.jq — the forge-neutral comment-form verdict rule
# (docs/delivery_graph_spec.md §7.1 `pr-reviews`, §7.3; design spec §13.2).
#
# Pure: no I/O. Included by every forge adapter's jq (`-L lib -L backends`), so
# github, gitea and gitlab cannot drift on what a verdict comment is.
#
# In single-account mode a forge refuses a formal review of one's own PR, and the
# verdict is posted as a plain comment (a GitLab note) instead. `pr-reviews` must
# still return it. A comment is a verdict when its first non-blank line is a
# markdown h2 naming one: `## <anything> verdict: APPROVE|REQUEST_CHANGES|COMMENT`
# (the verdict word in any case). `verdict` comes from that heading and `commit`
# from the body's `Reviewed-Head:` trailer (null when absent).
#
# It also holds the one rule for which verdict stands at a head (§4.2), applied
# by every adapter to its own `pr-reviews` list.
#
# Trust (§4.2, §7.3; GC81). Anyone who may comment can write a verdict-headed
# comment with a `Reviewed-Head:` trailer, so a verdict counts only when its
# author is trusted. Each adapter decides that from what its forge exposes and
# marks every entry `trusted: true|false`; the rules here read nothing but that
# mark. They fail closed: only a literal `true` is trusted, so an entry whose
# mark is false, null or missing never sets `reviewed_at_head`,
# `verdict_at_head`, `approved_at_head` or `approved_head_sha`.
#
# The same trust decides `patch_iteration` (§4.2): a `Patch iteration: n/m`
# comment is text too, and at the budget it escalates the PR, so only a trusted
# author's comment is counted.
#
#   verdict_heading            — the canonical heading prefix `pr-review` adds.
#   heading_verdict            — one line → approve|request-changes|comment|null.
#   body_verdict               — a body → the verdict its first non-blank line names, or null.
#   body_reviewed_head         — a body → the sha of its first `Reviewed-Head:` line, or null.
#   verdict_comments           — [{author, body, at, trusted}] →
#                                [{author, verdict, body, at, commit, trusted}],
#                                keeping only the verdict-headed comments.
#   is_trusted                 — one entry → true only when its `trusted` is `true`.
#   names_verdict_or_head      — a body → true when it could bear on a head: it is
#                                verdict-headed or carries a `Reviewed-Head:` line.
#   body_patch_iteration       — a body → the highest n of its `Patch iteration: n/m`
#                                lines, or null when it has none.
#   trust_matters              — a body → true when its author's trust can change a
#                                §4.2 field: names_verdict_or_head, or it carries a
#                                `Patch iteration: n/m` line. The curl adapters look
#                                up the trust of such bodies' authors only.
#   patch_iteration            — [{body, trusted, …}] (the PR's comments) → the highest
#                                n across the `Patch iteration: n/m` lines of the
#                                **trusted** entries, 0 when there is none (§4.2
#                                `patch_iteration`).
#   reviewed_at_head($sha)     — [{body, trusted, …}] (reviews and comments alike,
#                                verdicts or not) → true when a **trusted** entry
#                                carries a `Reviewed-Head:` line equal to $sha
#                                (§4.2 `reviewed_at_head`).
#   verdict_time               — a timestamp → epoch seconds (fractions kept), or null
#                                when it is not ISO-8601.
#   verdict_at_head($sha)      — a `pr-reviews` list ([{verdict, body, at, trusted, …}]) →
#                                approve|request-changes|comment|null: the verdict of
#                                the **latest trusted** entry naming $sha (§4.2
#                                `verdict_at_head`). An entry names $sha when its body
#                                carries a `Reviewed-Head:` line equal to it; only
#                                approve, request-changes and comment entries are
#                                verdicts (the entry's own: a formal review's state, a
#                                comment's heading), so a dismissed, revoked or pending
#                                entry is skipped and the verdict before it stands.
#                                Latest is by `at`. Ties and undated entries resolve
#                                against the approve: at one instant request-changes
#                                outranks comment outranks approve, an undated approve
#                                is the oldest entry and an undated request-changes or
#                                comment the newest.
#   approved_at_head($sha)     — the same list → true when verdict_at_head($sha) is
#                                `approve` (§4.2 `approved_at_head`): a later
#                                request-changes or comment verdict at $sha supersedes
#                                an approve there.
#   approved_head_sha($sha)    — the same list → $sha itself when approved_at_head($sha)
#                                (the current head wins over an approve dated later at
#                                another head: a head that returned to an earlier
#                                sha). Otherwise the head the latest approval names
#                                (its last `Reviewed-Head:` line, lower-cased; $sha
#                                itself when it names $sha), or null when no approval
#                                names a head (§4.2 `approved_head_sha`). Only
#                                trusted entries are approvals. This says
#                                which head was approved last, not whether that
#                                approval stands, so an approval here is an approve
#                                verdict, superseded or not, or a `dismissed` entry (a
#                                dismissed review, a revoked approval) unless its body
#                                is headed as a request-changes or comment verdict:
#                                the approve at the current head that was dismissed or
#                                revoked is still the last approval, and an older
#                                approve at another head is not. Latest is by `at`; a
#                                tie or an undated entry resolves towards the current
#                                head, so a head is never reported as moved on a doubt.
#   with_verdict_heading($v)   — a body about to be posted as verdict $v → that body,
#                                headed `## Adversarial review — verdict: <V>` when it
#                                has no verdict heading; an error when its heading
#                                names another verdict (gitlab: every verdict is a
#                                note, so a contradicting body is refused up front).
#   ensure_verdict_heading($v) — the same, except a body whose heading names another
#                                verdict is headed too, so its first line names $v
#                                (github, gitea: the formal review takes any body,
#                                and its comment fallback posts that same body).

include "shape";
include "graph";

def verdict_heading: "## Adversarial review — verdict: ";

def verdict_line_re: "^##[ \t].*verdict:[ \t]*(?<v>APPROVE|REQUEST_CHANGES|COMMENT)\\b";

def heading_verdict:
  (capture(verdict_line_re; "i").v // null)
  | if . == null then null
    else {"APPROVE": "approve", "REQUEST_CHANGES": "request-changes", "COMMENT": "comment"}[ascii_upcase] end;

# Lines split on "\n" first: jq's Oniguruma `^`/`$` do not reliably anchor at
# line boundaries.
def _verdict_lines: (. // "") | split("\n") | map(rtrimstr("\r"));

def _first_line: _verdict_lines | map(select(test("\\S"))) | first // "";

def body_verdict: _first_line | heading_verdict;

def body_reviewed_head:
  first(_verdict_lines[] | capture("^Reviewed-Head:[ \t]*(?<sha>[0-9A-Fa-f]+)[ \t]*$").sha) // null;

def verdict_comments:
  [ .[]
    | (.body // "") as $b
    | ($b | body_verdict) as $v
    | select($v != null)
    | { author: .author, verdict: $v, body: $b, at: .at, commit: ($b | body_reviewed_head),
        trusted: (.trusted == true) } ];

def is_trusted: .trusted == true;

def names_verdict_or_head: body_verdict != null or body_reviewed_head != null;

def body_patch_iteration:
  [ _verdict_lines[]
    | capture("^[ \t]*Patch iteration:[ \t]*(?<n>[0-9]+)[ \t]*/[ \t]*[0-9]+").n | tonumber ]
  | max;

def trust_matters: names_verdict_or_head or body_patch_iteration != null;

def patch_iteration:
  [ .[] | select(is_trusted) | .body | body_patch_iteration | select(. != null) ] | max // 0;

def verdict_time: if is_iso8601 then iso_epoch else null end;

# Input: one `pr-reviews` entry. Every head its body names, lower-cased.
def _reviewed_heads:
  [ .body | _verdict_lines[]
    | capture("^Reviewed-Head:[ \t]*(?<sha>[0-9A-Fa-f]+)[ \t]*$").sha | ascii_downcase ];

def reviewed_at_head($sha):
  ($sha // "" | ascii_downcase) as $head
  | $head != "" and any(.[] | select(is_trusted) | _reviewed_heads[]; . == $head);

# Input: one entry. Null for anything that is not a standing verdict (dismissed,
# pending, …); otherwise its rank among verdicts of one instant.
def _verdict_rank: {"approve": 0, "comment": 1, "request-changes": 2}[.verdict // ""];

# Input: one verdict entry. Its sort key: later sorts higher.
def _verdict_order:
  (.at | verdict_time) as $t
  | [ (if $t != null then 1 elif .verdict == "approve" then 0 else 2 end), ($t // 0), _verdict_rank ];

def verdict_at_head($sha):
  ($sha // "" | ascii_downcase) as $head
  | if $head == "" then null
    else [ .[] | select(is_trusted and _verdict_rank != null and any(_reviewed_heads[]; . == $head)) ]
         | max_by(_verdict_order) | .verdict? end;

def approved_at_head($sha): verdict_at_head($sha) == "approve";

# Input: one entry. True for an approval, standing or not: an approve verdict, or
# a dismissed entry that was one. A dismissed formal review keeps no state of its
# own (github reports only DISMISSED), so it counts unless its body is headed as
# another verdict.
def _was_approval:
  .verdict == "approve"
  or (.verdict == "dismissed" and (.body | body_verdict | . == null or . == "approve"));

def approved_head_sha($sha):
  ($sha // "" | ascii_downcase) as $head
  | if approved_at_head($sha) then $sha
    else [ .[] | select(is_trusted and _was_approval)
           | {heads: _reviewed_heads, t: (.at | verdict_time)}
           | select(.heads | length > 0)
           | .at_head = any(.heads[]; . == $head) ]
         | max_by([ (if .t != null then 1 elif .at_head then 2 else 0 end), (.t // 0), .at_head ])
         | if . == null then null elif .at_head then $sha else .heads | last end
    end;

def _headed($verdict): verdict_heading + ($verdict | ascii_upcase | gsub("-"; "_")) + "\n\n" + .;

def with_verdict_heading($verdict):
  . as $b
  | ($b | body_verdict) as $hv
  | if $hv == null then $b | _headed($verdict)
    elif $hv == $verdict then $b
    else error("body opens '\($b | _first_line)', a \($hv) verdict, not \($verdict); refusing") end;

def ensure_verdict_heading($verdict):
  if body_verdict == $verdict then . else _headed($verdict) end;
