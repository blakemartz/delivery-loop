#!/usr/bin/env bash
# grepq-lint-test.sh — self-test for scripts/lib/grepq-lint.sh, the gate's lint
# against a pipe into a quiet grep (#123). Proves every spelling of the
# construct is reported by file and line, and that the look-alikes (`||`, a
# here-string, a file argument, a counting grep, a comment) are not — so the
# lint can neither go blind nor block the fix it asks for.
#
# The gate lints this file too, so no sample below spells the construct out:
# each is written with $P for the pipe and only becomes one in the fixture.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
. scripts/lib/grepq-lint.sh

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
ok()   { echo "ok - $1"; }
fail() { echo "FAIL - $1" >&2; fails=$((fails + 1)); }
P='|'

# flagged LABEL LINE… — a file holding exactly these lines must be rejected,
# naming the file and the number of its last line.
flagged() {
  local label="$1" f="$work/case.sh" out rc=0; shift
  printf '%s\n' "$@" > "$f"
  out="$(grepq_lint "$f")" || rc=$?
  if [ "$rc" != 1 ]; then fail "$label: exit $rc, want 1"
  elif [ "${out%%:*}:$(cut -d: -f2 <<<"$out")" != "$f:$#" ]; then fail "$label: wrong location ($out)"
  else ok "$label: reported"; fi
}
# clean LABEL LINE… — a file holding exactly these lines must be accepted, silently.
clean() {
  local label="$1" f="$work/case.sh" out rc=0; shift
  printf '%s\n' "$@" > "$f"
  out="$(grepq_lint "$f")" || rc=$?
  if [ "$rc" = 0 ] && [ -z "$out" ]; then ok "$label: accepted"
  else fail "$label: exit $rc ($out)"; fi
}

flagged "plain"                       "producer $P grep -q needle"
flagged "flag cluster ending in q"    "producer $P grep -Fq -- needle"
flagged "flag cluster starting in q"  "producer $P grep -qxF -- needle"
flagged "q in a later flag"           "producer $P grep -i -e needle -q"
flagged "--quiet"                     "producer $P grep --quiet needle"
flagged "--silent"                    "producer $P grep --silent needle"
flagged "egrep"                       "producer $P egrep -q needle"
flagged "fgrep"                       "producer $P fgrep -q needle"
flagged "no space after the pipe"     "producer ${P}grep -q needle"
flagged "command grep"                "producer $P command grep -q needle"
flagged "last stage of a longer pipe" "producer $P grep a $P grep -q needle"
flagged "inside an eval string"       "expect name 'producer $P grep -q needle'"
flagged "inside a condition"          "  if [ \"\$rc\" = 1 ] && producer $P grep -q needle; then :; fi"
flagged "pipe at the end of the line" "producer $P" "  grep -q needle"
flagged "pipe, backslash, newline"    "producer $P \\" "  grep -q needle"
flagged "pipe at the start of a line" "producer \\" "  $P grep -q needle"
flagged "a comment between the two"   "producer $P" "# why" "  grep -q needle"
flagged "the second line of a file"   "true" "producer $P grep -q needle"

clean "|| is not a pipe"              "[ -f a ] $P$P grep -q needle file"
clean "|| at the end of the line"     "[ -f a ] $P$P" "  grep -q needle file"
clean "here-string"                   "grep -q needle <<<\"\$out\""
clean "file argument"                 "grep -qF -- needle \"\$tmp/log\""
clean "a quiet grep after a capture"  "out=\$(producer $P tail -n 1); grep -q needle <<<\"\$out\""
clean "a counting grep"               "[ \"\$(producer $P grep -c needle)\" = 0 ]"
clean "a filtering grep"              "producer $P grep needle $P tail -n 1"
clean "quiet grep after && of a pipe" "producer $P grep a > f && grep -q needle f"
clean "quiet grep after ; of a pipe"  "producer $P grep a > f; grep -q needle f"
clean "comment-only line"             "  # producer $P grep -q needle"
clean "quiet grep on its own line"    "producer" "grep -q needle file"

# Directories are searched recursively, every offending line is listed, and a
# clean file beside them adds nothing.
mkdir -p "$work/tree/sub"
printf '%s\n' "true" "a $P grep -q b" > "$work/tree/one.sh"
printf '%s\n' "a $P grep -qi b" "c $P grep -c d" "e $P fgrep -q f" > "$work/tree/sub/two.sh"
printf '%s\n' "grep -q b file" > "$work/tree/sub/clean.sh"
rc=0; out="$(grepq_lint "$work/tree")" || rc=$?
want="$work/tree/one.sh:2:a $P grep -q b
$work/tree/sub/two.sh:1:a $P grep -qi b
$work/tree/sub/two.sh:3:e $P fgrep -q f"
if [ "$rc" = 1 ] && [ "$out" = "$want" ]; then ok "directory: every offending line listed, recursively"
else fail "directory: exit $rc ($out)"; fi

rc=0; out="$(grepq_lint "$work/tree/sub/clean.sh" "$work/empty-is-missing" 2>/dev/null)" || rc=$?
if [ "$rc" = 2 ]; then ok "unreadable path: exit 2"; else fail "unreadable path: exit $rc, want 2"; fi

[ "$fails" -eq 0 ] || { echo "grepq-lint-test: $fails failure(s)" >&2; exit 1; }
echo "grepq-lint-test: all passed"
